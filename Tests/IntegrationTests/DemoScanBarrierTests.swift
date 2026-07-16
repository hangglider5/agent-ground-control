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
        let lease = await coordinator.beginExclusiveScanPause()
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
        let firstLease = await coordinator.beginExclusiveScanPause()

        let queuedLease = Task { await coordinator.beginExclusiveScanPause() }
        try await waitForPauseWaiterCount(1, coordinator: coordinator)
        let explicitScan = Task { try await coordinator.scanNow(reason: .manual) }
        try await waitForPauseWaiterCount(2, coordinator: coordinator)

        await coordinator.endExclusiveScanPause(firstLease)
        let secondLease = await queuedLease.value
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

    func coordinator(scanner: any RuntimeScanning) -> ScanCoordinator {
        ScanCoordinator(
            scanner: scanner,
            graphBuilder: GraphBuilder(),
            ruleEvaluator: RuleEngine.default,
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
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

private enum BarrierTestError: Error {
    case demoFailed
    case waiterMissing
}
