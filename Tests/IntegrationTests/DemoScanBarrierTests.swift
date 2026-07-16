import DemoLab
import Foundation
import GroundControlModel
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentDaemonCore

final class DemoScanBarrierTests: XCTestCase {
    func testStartAllBlocksConcurrentExplicitScanUntilCompleteSuiteIsVisible() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let controller = BarrierDemoController()
        let scanner = StageAwareScanner(controller: controller)
        let coordinator = fixture.coordinator(scanner: scanner)
        let service = AgentDaemonService(
            scanCoordinator: coordinator,
            store: fixture.store,
            startupFailure: nil,
            demoController: controller
        )

        let start = Task {
            await service.handle(WireRequest(requestID: "demo-start", body: .demo(.start)))
        }
        await controller.waitUntilStartAllEntered()
        let concurrent = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPausedScanWaiter(coordinator)

        let scanCountBeforeRelease = await scanner.scanCount
        XCTAssertEqual(scanCountBeforeRelease, 0)
        await controller.releaseStartAll()

        let response = await start.value
        let concurrentSnapshot = try await concurrent.value
        XCTAssertNotNil(response.body)
        XCTAssertTrue(concurrentSnapshot.runs.allSatisfy { $0.agentKind != .generic })
        let completedFlags = await scanner.completedFlags
        let remainsPaused = await coordinator.hasExclusiveScanPause()
        XCTAssertEqual(completedFlags, [true, true])
        XCTAssertFalse(remainsPaused)
    }

    func testDemoFailureAndCancellationReleaseBarrierAndRestorePeriodicScanning() async throws {
        for mode in [BarrierDemoController.Completion.failure, .waitForCancellation] {
            let fixture = try BarrierFixture()
            defer { fixture.remove() }
            let controller = BarrierDemoController(completion: mode)
            let scanner = StageAwareScanner(controller: controller)
            let coordinator = fixture.coordinator(scanner: scanner)
            await coordinator.startPeriodicScan(interval: .seconds(60))
            let service = AgentDaemonService(
                scanCoordinator: coordinator,
                store: fixture.store,
                startupFailure: nil,
                demoController: controller
            )

            let start = Task {
                await service.handle(
                    WireRequest(requestID: "demo-\(mode)", body: .demo(.start))
                )
            }
            await controller.waitUntilStartAllEntered()
            if mode == .waitForCancellation {
                start.cancel()
                await controller.releaseStartAll()
            }
            _ = await start.value

            let remainsPaused = await coordinator.hasExclusiveScanPause()
            let periodicRestored = await coordinator.hasPeriodicScanTask()
            XCTAssertFalse(remainsPaused, "mode: \(mode)")
            XCTAssertTrue(periodicRestored, "mode: \(mode)")
            await coordinator.stopPeriodicScan()
        }
    }

    func testCancelledExplicitScanRemovesItsBarrierWaiterWithoutWaitingForRelease() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let controller = BarrierDemoController()
        let coordinator = fixture.coordinator(scanner: StageAwareScanner(controller: controller))
        let lease = try await coordinator.beginExclusiveScanPause()
        let scan = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPausedScanWaiter(coordinator)

        scan.cancel()
        for _ in 0..<10_000 {
            if await coordinator.exclusiveScanPauseWaiterCount() == 0 { break }
            await Task.yield()
        }

        let waiterCount = await coordinator.exclusiveScanPauseWaiterCount()
        XCTAssertEqual(waiterCount, 0)
        do {
            _ = try await scan.value
            XCTFail("Cancelled explicit scan must not execute after barrier release")
        } catch is CancellationError {
        }
        let remainsPaused = await coordinator.hasExclusiveScanPause()
        XCTAssertTrue(remainsPaused)
        await coordinator.endExclusiveScanPause(lease)
    }

    func testQueuedExplicitScanWaitsAcrossConsecutiveExclusiveLeases() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let controller = BarrierDemoController()
        let scanner = StageAwareScanner(controller: controller)
        let coordinator = fixture.coordinator(scanner: scanner)
        let firstLease = try await coordinator.beginExclusiveScanPause()

        let queuedLease = Task { try await coordinator.beginExclusiveScanPause() }
        try await waitForPauseWaiterCount(1, coordinator: coordinator)
        let explicitScan = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPauseWaiterCount(2, coordinator: coordinator)

        await coordinator.endExclusiveScanPause(firstLease)
        let secondLease = try await queuedLease.value
        for _ in 0..<10_000 {
            if await scanner.scanCount > 0 { break }
            await Task.yield()
        }

        let countDuringSecondLease = await scanner.scanCount
        XCTAssertEqual(
            countDuringSecondLease,
            0,
            "Explicit scan must recheck the barrier after the queued lease acquires it"
        )
        await coordinator.endExclusiveScanPause(secondLease)
        _ = try await explicitScan.value
        let finalCount = await scanner.scanCount
        XCTAssertEqual(finalCount, 1)
    }

    func testCancelledQueuedLeaseIsRemovedBeforeCurrentLeaseEnds() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let controller = BarrierDemoController()
        let scanner = StageAwareScanner(controller: controller)
        let coordinator = fixture.coordinator(scanner: scanner)
        await coordinator.startPeriodicScan(interval: .seconds(60))
        let firstLease = try await coordinator.beginExclusiveScanPause()
        let queuedLease = Task { try await coordinator.beginExclusiveScanPause() }
        try await waitForPauseWaiterCount(1, coordinator: coordinator)
        let explicitScan = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPauseWaiterCount(2, coordinator: coordinator)

        queuedLease.cancel()
        for _ in 0..<10_000 {
            if await coordinator.exclusiveLeaseWaiterCount() == 0 { break }
            await Task.yield()
        }

        let queuedCount = await coordinator.exclusiveLeaseWaiterCount()
        XCTAssertEqual(queuedCount, 0, "Cancellation must remove a queued lease request")
        await coordinator.endExclusiveScanPause(firstLease)
        do {
            let accidentallyGrantedLease = try await queuedLease.value
            await coordinator.endExclusiveScanPause(accidentallyGrantedLease)
            XCTFail("Cancelled queued lease must not be granted")
        } catch is CancellationError {
        }
        _ = try await explicitScan.value
        let finalScanCount = await scanner.scanCount
        XCTAssertEqual(finalScanCount, 1)
        let periodicRestored = await coordinator.hasPeriodicScanTask()
        XCTAssertTrue(periodicRestored)
        await coordinator.stopPeriodicScan()
    }

    func testLeaseCancellationBeforeEnqueueLeavesNoBookkeeping() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let enqueueBarrier = OneShotAsyncBarrier()
        let cancellationSignal = AsyncSignal()
        let coordinator = fixture.coordinator(
            scanner: StageAwareScanner(controller: BarrierDemoController()),
            leaseTestHooks: ScanLeaseTestHooks(
                beforeEnqueue: { _ in await enqueueBarrier.enter() },
                onCancel: { _ in await cancellationSignal.signal() }
            )
        )
        let acquisition = Task { try await coordinator.beginExclusiveScanPause() }
        await enqueueBarrier.waitUntilEntered()

        acquisition.cancel()
        await cancellationSignal.wait()
        await enqueueBarrier.release()
        await assertCancelled(acquisition)
        try await waitForEmptyLeaseState(coordinator)
        let remainsPaused = await coordinator.hasExclusiveScanPause()
        XCTAssertFalse(remainsPaused)
    }

    func testLeaseCancellationAfterGrantResumeReclaimsLeaseBeforeReturn() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let returnBarrier = OneShotAsyncBarrier()
        let cancellationSignal = AsyncSignal()
        let coordinator = fixture.coordinator(
            scanner: StageAwareScanner(controller: BarrierDemoController()),
            leaseTestHooks: ScanLeaseTestHooks(
                afterGrantResume: { _ in await returnBarrier.enter() },
                onCancel: { _ in await cancellationSignal.signal() }
            )
        )
        await coordinator.startPeriodicScan(interval: .seconds(60))
        let acquisition = Task { try await coordinator.beginExclusiveScanPause() }
        await returnBarrier.waitUntilEntered()

        acquisition.cancel()
        await cancellationSignal.wait()
        await returnBarrier.release()
        await assertCancelled(acquisition)
        try await waitForEmptyLeaseState(coordinator)
        let remainsPaused = await coordinator.hasExclusiveScanPause()
        let periodicRestored = await coordinator.hasPeriodicScanTask()
        XCTAssertFalse(remainsPaused)
        XCTAssertTrue(periodicRestored)
        await coordinator.stopPeriodicScan()
    }

    func testLeaseHandoffCancellationReclaimsGrantAndWakesOrdinaryScan() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let grantBarrier = NthCallAsyncBarrier(target: 2)
        let cancellationSignal = AsyncSignal()
        let scanner = StageAwareScanner(controller: BarrierDemoController())
        let coordinator = fixture.coordinator(
            scanner: scanner,
            leaseTestHooks: ScanLeaseTestHooks(
                beforeGrantResume: { _ in await grantBarrier.enter() },
                onCancel: { _ in await cancellationSignal.signal() }
            )
        )
        await coordinator.startPeriodicScan(interval: .seconds(60))
        let firstLease = try await coordinator.beginExclusiveScanPause()
        let queuedLease = Task { try await coordinator.beginExclusiveScanPause() }
        try await waitForPauseWaiterCount(1, coordinator: coordinator)
        let explicitScan = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPauseWaiterCount(2, coordinator: coordinator)

        let handoff = Task { await coordinator.endExclusiveScanPause(firstLease) }
        await grantBarrier.waitUntilTargetEntered()
        queuedLease.cancel()
        await cancellationSignal.wait()
        await grantBarrier.releaseTarget()

        await handoff.value
        await assertCancelled(queuedLease)
        _ = try await explicitScan.value
        try await waitForEmptyLeaseState(coordinator)
        let finalScanCount = await scanner.scanCount
        let remainsPaused = await coordinator.hasExclusiveScanPause()
        let periodicRestored = await coordinator.hasPeriodicScanTask()
        XCTAssertEqual(finalScanCount, 1)
        XCTAssertFalse(remainsPaused)
        XCTAssertTrue(periodicRestored)
        await coordinator.stopPeriodicScan()
    }

    func testLeaseEndCancellationRaceStressLeavesNoLeaseOrWaiters() async throws {
        let fixture = try BarrierFixture()
        defer { fixture.remove() }
        let coordinator = fixture.coordinator(
            scanner: StageAwareScanner(controller: BarrierDemoController())
        )

        for _ in 0..<200 {
            let firstLease = try await coordinator.beginExclusiveScanPause()
            let queuedLease = Task { try await coordinator.beginExclusiveScanPause() }
            try await waitForPauseWaiterCount(1, coordinator: coordinator)
            let handoff = Task { await coordinator.endExclusiveScanPause(firstLease) }
            queuedLease.cancel()
            await handoff.value
            do {
                let deliveredLease = try await queuedLease.value
                await coordinator.endExclusiveScanPause(deliveredLease)
            } catch is CancellationError {
            }
            try await waitForEmptyLeaseState(coordinator)
        }
    }

    private func waitForPausedScanWaiter(_ coordinator: ScanCoordinator) async throws {
        for _ in 0..<10_000 {
            if await coordinator.exclusiveScanPauseWaiterCount() == 1 { return }
            await Task.yield()
        }
        XCTFail("Concurrent explicit scan never reached the exclusive barrier")
        throw BarrierTestError.waiterMissing
    }

    private func waitForPauseWaiterCount(
        _ count: Int,
        coordinator: ScanCoordinator
    ) async throws {
        for _ in 0..<10_000 {
            if await coordinator.exclusiveScanPauseWaiterCount() == count { return }
            await Task.yield()
        }
        XCTFail("Exclusive barrier never reached waiter count \(count)")
        throw BarrierTestError.waiterMissing
    }

    private func waitForEmptyLeaseState(_ coordinator: ScanCoordinator) async throws {
        var lastState = await coordinator.exclusiveScanLeaseDebugState()
        for _ in 0..<10_000 {
            lastState = await coordinator.exclusiveScanLeaseDebugState()
            if lastState
                == ScanLeaseDebugState(
                    pendingCount: 0,
                    queuedCount: 0,
                    activeUndeliveredCount: 0,
                    cancelledBeforeEnqueueCount: 0
                )
            {
                return
            }
            await Task.yield()
        }
        XCTFail("Lease bookkeeping did not drain: \(lastState)")
        throw BarrierTestError.waiterMissing
    }

    private func assertCancelled(_ task: Task<ScanPauseLease, Error>) async {
        do {
            _ = try await task.value
            XCTFail("Cancelled lease acquisition must throw")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }
}

private struct BarrierFixture {
    let root: URL
    let store: GroundControlStore

    init() throws {
        root = URL(
            fileURLWithPath: "/private/tmp/agc-demo-barrier-\(UUID().uuidString)",
            isDirectory: true
        )
        let paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("db.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        store = try GroundControlStore(paths: paths)
    }

    func coordinator(
        scanner: any RuntimeScanning,
        leaseTestHooks: ScanLeaseTestHooks = ScanLeaseTestHooks()
    ) -> ScanCoordinator {
        ScanCoordinator(
            scanner: scanner,
            graphBuilder: GraphBuilder(),
            ruleEvaluator: RuleEngine.default,
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in },
            leaseTestHooks: leaseTestHooks
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor BarrierDemoController: DemoControlling {
    enum Completion: String, Sendable {
        case success
        case failure
        case waitForCancellation
    }

    private let completion: Completion
    private var entered = false
    private var complete = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(completion: Completion = .success) { self.completion = completion }

    func start(_: DemoScenarioID) async throws -> DemoRegistry { try await startAll() }

    func startAll() async throws -> DemoRegistry {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        if completion == .failure { throw BarrierTestError.demoFailed }
        await withCheckedContinuation { releaseWaiters.append($0) }
        complete = true
        return DemoRegistry()
    }

    func stop() async throws {}
    func status() throws -> DemoRegistry { DemoRegistry() }

    func waitUntilStartAllEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func releaseStartAll() {
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }

    func isComplete() -> Bool { complete }
}

private actor StageAwareScanner: RuntimeScanning {
    private let controller: BarrierDemoController
    private(set) var completedFlags: [Bool] = []

    init(controller: BarrierDemoController) { self.controller = controller }

    var scanCount: Int { completedFlags.count }

    func scan() async -> ObservationBatch {
        let complete = await controller.isComplete()
        completedFlags.append(complete)
        return ObservationBatch(
            observedAt: Date(),
            processes: complete ? [] : [Self.partialProcess],
            ports: [],
            services: [],
            worktrees: [],
            identities: [],
            capabilityErrors: []
        )
    }

    private static let partialProcess = ProcessObservation(
        identity: ProcessIdentity(
            uid: 501,
            pid: 41,
            startedAt: Date(timeIntervalSince1970: 100),
            executablePath: "/usr/local/bin/node"
        ),
        resourceID: ResourceID("process:partial-demo"),
        parentPID: 1,
        commandName: "node",
        cpuPercent: 0,
        residentBytes: 0,
        workingDirectory: nil
    )
}

private actor OneShotAsyncBarrier {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enter() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor NthCallAsyncBarrier {
    private let target: Int
    private var count = 0
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(target: Int) { self.target = target }

    func enter() async {
        count += 1
        guard count == target else { return }
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters.removeAll()
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilTargetEntered() async {
        if count >= target { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func releaseTarget() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor AsyncSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signalled = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private enum BarrierTestError: Error {
    case demoFailed
    case waiterMissing
}
