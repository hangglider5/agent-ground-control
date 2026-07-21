import ActionPlanner
import Darwin
import DemoLab
import Foundation
import GroundControlModel
import LocalProtocol
import NativeExecutor
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentDaemonCore

final class DemoLabEndToEndTests: XCTestCase {
    func testParentExitLeavesBrowserOrphan() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.orphanBrowser)
        let snapshot = try await harness.scanUntil {
            $0.findings.contains { $0.kind == .orphanBrowser }
        }

        XCTAssertTrue(snapshot.findings.contains { $0.kind == .orphanBrowser })
        XCTAssertTrue(snapshot.runs.contains { $0.agentKind == .demo && $0.state == .orphaned })
    }

    func testTwoFixtureRunsProduceOnePortOwnershipConflict() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.portConflict)

        let snapshot = try await harness.coordinator.scanNow(reason: .manual)
        let conflicts = snapshot.findings.filter { $0.kind == .portOwnershipConflict }

        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].runIDs.count, 2)
    }

    func testDirtyWorktreeBlocksPreviewAndIssuesNoToken() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.dirtyWorktree)
        let snapshot = try await harness.scanUntil {
            $0.findings.contains {
                $0.kind == .orphanBrowser || $0.kind == .orphanProcessTree
            }
        }
        let finding = try XCTUnwrap(
            snapshot.findings.first {
                $0.kind == .orphanBrowser || $0.kind == .orphanProcessTree
            }
        )

        let preview = try await harness.actions.preview(findingID: finding.id)

        XCTAssertNil(preview.confirmationToken)
        XCTAssertTrue(preview.plan.blockers.contains { $0.code == .dirtyWorktree })
    }

    func testAdapterTimeoutKeepsProcessObservationsAvailable() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.adapterTimeout)

        let snapshot = try await harness.coordinator.scanNow(reason: .manual)

        XCTAssertTrue(
            snapshot.resources.contains { resource in
                if case .process = resource { return true }
                return false
            })
        XCTAssertTrue(
            snapshot.capabilityErrors.contains {
                $0.capability == "demo_adapter" && $0.code == "timed_out"
            })
    }

    func testEligibleOrphanTerminatesAndRecordsSucceededReceipt() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.orphanBrowser)
        let orphaned = try await harness.scanUntil {
            $0.findings.contains { $0.kind == .orphanBrowser }
        }
        let finding = try XCTUnwrap(orphaned.findings.first { $0.kind == .orphanBrowser })
        let affectedBefore = Set(finding.resourceIDs)
        let previewResponse = try await harness.client.send(.planCleanup(finding.id))
        guard case .plan(let preview)? = previewResponse.body else {
            return XCTFail("Expected cleanup plan over daemon socket")
        }
        let token = try XCTUnwrap(
            preview.confirmationToken,
            "blockers: \(preview.plan.blockers.map(\.code))"
        )

        let confirmResponse = try await harness.client.send(
            .confirmCleanup(findingID: finding.id, confirmationToken: token)
        )
        guard case .receipt(let receipt)? = confirmResponse.body else {
            return XCTFail("Expected cleanup receipt over daemon socket")
        }
        let latestSnapshot = try await harness.store.latestSnapshot()
        let after = try XCTUnwrap(latestSnapshot)
        let receipts = try await harness.store.listReceipts(limit: 10)

        XCTAssertEqual(receipt.outcome, .succeeded)
        XCTAssertEqual(receipt.postActionSnapshotID, after.id)
        XCTAssertTrue(affectedBefore.isDisjoint(with: Set(after.resources.map(\.id))))
        XCTAssertEqual(receipts, [receipt])
    }

    func testUnknownRunReturnsNoToken() async throws {
        let harness = try await Harness(ruleEvaluator: UnknownEligibleEvaluator())
        addTeardownBlock { try await harness.close() }
        _ = try await harness.controller.start(.adapterTimeout)
        let snapshot = try await harness.coordinator.scanNow(reason: .manual)
        let finding = try XCTUnwrap(snapshot.findings.first)

        let preview = try await harness.actions.preview(findingID: finding.id)

        XCTAssertNil(preview.confirmationToken)
        XCTAssertTrue(preview.plan.blockers.contains { $0.code == .unknownRun })
    }

    func testWireDemoStartCreatesCompleteSuiteAndStopCleansEveryScenario() async throws {
        let harness = try await Harness()
        addTeardownBlock { try await harness.close() }

        let started = try await harness.client.send(.demo(.start))
        guard case .demoStatus(let startedJSON)? = started.body else {
            return XCTFail("Expected demo status over daemon socket")
        }
        let registry = try JSONDecoder.groundControl.decode(
            DemoRegistry.self,
            from: Data(startedJSON.utf8)
        )
        XCTAssertEqual(registry.runs.count, 5)
        XCTAssertEqual(
            Set(registry.runs.map { $0.runID.rawValue.split(separator: ":")[1] }),
            Set(DemoScenarioID.allCases.map { Substring($0.rawValue) })
        )

        let status = try await harness.client.send(.demo(.status))
        XCTAssertEqual(status.body, .demoStatus(startedJSON))
        let stopped = try await harness.client.send(.demo(.stop))
        XCTAssertEqual(stopped.body, .demoStatus("stopped"))
        let afterStop = try await harness.demoStatus()
        XCTAssertEqual(afterStop, DemoRegistry())
    }
}

private final class Harness: @unchecked Sendable {
    let root: URL
    let controller: DemoController
    let coordinator: ScanCoordinator
    let actions: ActionCoordinator
    let store: GroundControlStore
    let client: DaemonClient
    private let paths: GroundControlPaths
    private let server: DaemonServer

    init(ruleEvaluator: any RuleEvaluating = RuleEngine.default) async throws {
        root = URL(
            fileURLWithPath: "/private/tmp/agc-e2e-\(UUID().uuidString)",
            isDirectory: true
        )
        let paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        self.paths = paths
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/agent-fixture")
            .resolvingSymlinksInPath()
        controller = DemoController(paths: paths, fixtureExecutableURL: fixtureURL)
        store = try GroundControlStore(paths: paths)
        let scanner = DemoRuntimeScanner(
            base: RuntimeScanner(),
            registryURL: paths.demoRegistryURL,
            fixtureExecutableURL: fixtureURL
        )
        let coordinator = ScanCoordinator(
            scanner: scanner,
            graphBuilder: GraphBuilder(),
            ruleEvaluator: ruleEvaluator,
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        self.coordinator = coordinator
        actions = ActionCoordinator(
            scanner: coordinator,
            planner: ActionPlanner(),
            validator: ActionValidator(),
            tokenVault: ConfirmationVault(),
            executor: NativeExecutor(allowedLaunchdLabels: []),
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let service = AgentDaemonService(
            scanCoordinator: coordinator,
            store: store,
            startupFailure: nil,
            actionCoordinator: actions,
            demoController: controller
        )
        server = try DaemonServer(socketURL: paths.socketURL)
        client = DaemonClient(socketURL: paths.socketURL)
        try await server.start { request in await service.handle(request) }
    }

    func close() async throws {
        let registry = try? await controller.status()
        await server.stop()
        try await controller.stop()
        for identity in registry?.runs.flatMap(\.fixtureProcessIdentities) ?? []
        where DemoProcessIdentity.stillMatches(identity) {
            throw IntegrationCleanupError.fixtureStillRunning(identity.pid)
        }
        for port in registry?.runs.flatMap(\.ports) ?? [] where !Self.canBind(port: port) {
            throw IntegrationCleanupError.portStillListening(port)
        }
        if FileManager.default.fileExists(atPath: paths.socketURL.path) {
            throw IntegrationCleanupError.socketStillPresent
        }
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw IntegrationCleanupError.temporaryRootStillPresent
        }
    }

    func scanUntil(
        timeout: Duration = .seconds(5),
        _ predicate: (RuntimeSnapshot) -> Bool
    ) async throws -> RuntimeSnapshot {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        repeat {
            let snapshot = try await coordinator.scanNow(reason: .manual)
            if predicate(snapshot) { return snapshot }
            try await clock.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        throw IntegrationCleanupError.deadlineExceeded
    }

    func demoStatus() async throws -> DemoRegistry {
        try await controller.status()
    }

    private static func canBind(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }
}

private enum IntegrationCleanupError: Error {
    case fixtureStillRunning(Int32)
    case portStillListening(UInt16)
    case socketStillPresent
    case temporaryRootStillPresent
    case deadlineExceeded
}

private struct UnknownEligibleEvaluator: RuleEvaluating {
    func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings _: [Finding],
        now: Date
    ) -> RuleEvaluation {
        guard let run = graph.runs.first, let resourceID = run.resourceIDs.first else {
            return RuleEvaluation(runStates: [:], findings: [])
        }
        let finding = Finding(
            id: FindingID("finding:unknown-e2e"),
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: .eligible,
            runIDs: [run.id],
            resourceIDs: [resourceID],
            ruleVersion: "unknown-e2e/v1",
            evidence: [
                EvidenceReference(
                    source: "e2e",
                    key: resourceID.rawValue,
                    confidence: .verified,
                    observedAt: now
                )
            ],
            firstObservedAt: now,
            lastObservedAt: now,
            dismissed: false
        )
        return RuleEvaluation(runStates: [run.id: .unknown], findings: [finding])
    }
}
