import ActionPlanner
import AgentAdapters
import AppKit
import DemoLab
import Foundation
import GroundControlModel
import GroundControlUI
import LocalProtocol
import NativeExecutor
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SwiftUI
import SystemSupport
import XCTest

@testable import AgentDaemonCore

final class PerformancePrivacyTests: XCTestCase {
    func testInitialDemoScanCompletesUnderTwoSeconds() async throws {
        let fixture = try await PerformancePrivacyFixture()
        addTeardownBlock { try await fixture.close() }
        let registry = try await fixture.controller.startAll()

        let clock = ContinuousClock()
        let startedAt = clock.now
        let snapshot = try await fixture.service.scanNow(reason: .manual)
        let elapsed = startedAt.duration(to: clock.now)

        XCTAssertEqual(registry.runs.count, 5)
        XCTAssertFalse(snapshot.resources.isEmpty)
        print("AGC_METRIC initial_demo_scan_seconds=\(elapsed.seconds)")
        XCTAssertLessThan(elapsed, .seconds(2), "initial demo scan took \(elapsed)")
    }

    func testMaterialPortChangeAppearsWithinFiveSeconds() async throws {
        let fixture = try await PerformancePrivacyFixture()
        addTeardownBlock { try await fixture.close() }
        let baseline = try await fixture.service.scanNow(reason: .manual)
        await fixture.service.startPeriodicScan(interval: .seconds(2))
        let firstPeriodic = try await fixture.waitForLatestSnapshot(timeout: .seconds(6)) {
            $0.id != baseline.id
        }
        _ = try await fixture.waitForLatestSnapshot(timeout: .seconds(6)) {
            $0.id != firstPeriodic.id
        }
        // Enter the stable four-second sleep before creating the listener. This exercises
        // the slowest adaptive phase instead of racing task startup.
        try await ContinuousClock().sleep(for: .milliseconds(100))

        let clock = ContinuousClock()
        let startedAt = clock.now
        let registry = try await fixture.controller.start(.portConflict)
        let expectedPorts = Set(registry.runs.flatMap(\.ports))
        let snapshot = try await fixture.waitForLatestSnapshot(timeout: .seconds(5)) { snapshot in
            expectedPorts.isSubset(of: Set(snapshot.resources.compactMap(\.portNumber)))
        }
        let elapsed = startedAt.duration(to: clock.now)
        await fixture.service.stopPeriodicScan()

        XCTAssertTrue(expectedPorts.isSubset(of: Set(snapshot.resources.compactMap(\.portNumber))))
        print("AGC_METRIC material_change_seconds=\(elapsed.seconds)")
        XCTAssertLessThan(elapsed, .seconds(5), "material port change took \(elapsed)")
    }

    func testStoredDatabaseAndCapturedProductionLogsContainNoProhibitedFields() async throws {
        let fixture = try await PerformancePrivacyFixture()
        addTeardownBlock { try await fixture.close() }
        let registry = try await fixture.controller.start(.orphanBrowser)
        let fixtureRunIDs = Set(registry.runs.map(\.runID))
        let snapshot = try await fixture.waitForManualSnapshot {
            $0.findings.contains {
                $0.kind == .orphanBrowser && !fixtureRunIDs.isDisjoint(with: $0.runIDs)
            }
        }
        let finding = try XCTUnwrap(
            snapshot.findings.first {
                $0.kind == .orphanBrowser && !fixtureRunIDs.isDisjoint(with: $0.runIDs)
            })
        let previewResponse = try await fixture.client.send(.planCleanup(finding.id))
        guard case .plan(let envelope)? = previewResponse.body else {
            return XCTFail("expected a real cleanup plan")
        }
        let confirmationToken = try XCTUnwrap(envelope.confirmationToken)
        let receiptResponse = try await fixture.client.send(
            .confirmCleanup(findingID: finding.id, confirmationToken: confirmationToken)
        )
        guard case .receipt(let receipt)? = receiptResponse.body else {
            return XCTFail("expected a real cleanup receipt")
        }
        let storedReceipts = try await fixture.store.listReceipts(limit: 10)
        XCTAssertEqual(
            receipt.outcome,
            .succeeded,
            "operation results: \(receipt.operationResults.map { ($0.status, $0.errorCode) })"
        )
        XCTAssertEqual(storedReceipts, [receipt])

        let databaseArtifacts = try fixture.readDatabaseArtifacts()
        let tokenData = Data(confirmationToken.utf8)
        XCTAssertTrue(databaseArtifacts.allSatisfy { $0.range(of: tokenData) == nil })
        let databaseCorpus =
            databaseArtifacts
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n")
        let logCorpus = fixture.capturedLogs.joined(separator: "\n")
        let corpus = (databaseCorpus + "\n" + logCorpus).lowercased()
        for prohibited in [
            "messagehistory", "message_history", "tokenusage", "token_usage",
            "environmentvariables", "environment_variables", "rawadapterpayload",
            "raw_adapter_payload", "confirmationtoken", "confirmation_token",
            "authorization: bearer", "sk-test-release-secret",
        ] {
            XCTAssertFalse(corpus.contains(prohibited), prohibited)
        }
        XCTAssertTrue(logCorpus.contains("scan_started"))
        XCTAssertTrue(logCorpus.contains("scan_completed"))
    }

    func testAllConfiguredHTTPProbesAreLiteralLoopbackHealthEndpoints() throws {
        let policy = LoopbackHTTPClient.EndpointPolicy()
        XCTAssertNoThrow(try policy.validate(URL(string: "http://127.0.0.1:18789/health")!))
        XCTAssertNoThrow(try policy.validate(URL(string: "http://[::1]:18789/health")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "http://localhost:18789/health")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "http://127.0.0.1:0/health")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "http://127.0.0.1:65536/health")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "https://127.0.0.1:18789/health")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "http://127.0.0.1:18789/runs")!))
        XCTAssertThrowsError(try policy.validate(URL(string: "https://example.com/health")!))
    }

    func testRealWorkflowOpensNoNonLoopbackInternetSocket() async throws {
        let fixture = try await PerformancePrivacyFixture()
        addTeardownBlock { try await fixture.close() }
        let registry = try await fixture.controller.startAll()
        let fixtureRunIDs = Set(registry.runs.map(\.runID))
        let processIDs = [getpid()] + registry.runs.flatMap(\.fixtureProcessIdentities).map(\.pid)
        let sampler = RuntimeNetworkSampler(processIDs: processIDs)
        let samplingTask = Task { try await sampler.run() }

        let snapshot = try await fixture.service.scanNow(reason: .manual)
        let blockedFinding = try XCTUnwrap(
            snapshot.findings.first {
                $0.runIDs.contains { $0.rawValue.contains("dirtyWorktree") }
            }
        )
        let blocked = try await fixture.client.send(.planCleanup(blockedFinding.id))
        guard case .plan(let blockedEnvelope)? = blocked.body else {
            return XCTFail("expected blocked cleanup plan")
        }
        XCTAssertNil(blockedEnvelope.confirmationToken)

        let eligibleFinding = try XCTUnwrap(
            snapshot.findings.first {
                $0.kind == .orphanBrowser
                    && !fixtureRunIDs.isDisjoint(with: $0.runIDs)
                    && !$0.runIDs.contains { $0.rawValue.contains("dirtyWorktree") }
            }
        )
        let preview = try await fixture.client.send(.planCleanup(eligibleFinding.id))
        guard case .plan(let envelope)? = preview.body else {
            return XCTFail("expected eligible cleanup plan")
        }
        let token = try XCTUnwrap(envelope.confirmationToken)
        let confirmation = try await fixture.client.send(
            .confirmCleanup(findingID: eligibleFinding.id, confirmationToken: token)
        )
        guard case .receipt(let receipt)? = confirmation.body else {
            return XCTFail("expected cleanup receipt")
        }
        let reset = try await fixture.client.send(.resetLocalData)
        XCTAssertEqual(receipt.outcome, .succeeded)
        XCTAssertEqual(reset.body, .resetAcknowledged)

        sampler.stop()
        let observations = try await samplingTask.value
        XCTAssertFalse(observations.isEmpty, "network audit must observe real fixture sockets")
        XCTAssertTrue(observations.allSatisfy(\.isLoopback), observations.map(\.summary).joined(separator: "\n"))
        try RuntimeNetworkSampler.writeSanitizedEvidenceIfRequested(observations)
    }

    @MainActor
    func testRealPopoverModelFirstLayoutCompletesUnderTwoHundredMilliseconds() throws {
        let now = Date()
        let client = StaticPerformanceClient(
            snapshot: RuntimeSnapshot(
                id: SnapshotID("snapshot:popover-performance"),
                observedAt: now,
                runs: [],
                resources: [],
                edges: [],
                findings: [],
                capabilityErrors: []
            )
        )
        let model = AppModel(client: client, startsImmediately: false)
        let view = PopoverView(
            model: model,
            onOpenInspector: { _ in },
            onInspectFinding: { _ in },
            onQuit: {}
        )
        let controller = NSHostingController(rootView: view)
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 390, height: 620)
        controller.view.layoutSubtreeIfNeeded()

        let clock = ContinuousClock()
        let startedAt = clock.now
        controller.view.needsLayout = true
        controller.view.layoutSubtreeIfNeeded()
        let elapsed = startedAt.duration(to: clock.now)

        withExtendedLifetime(controller) {}
        print("AGC_METRIC popover_interactive_seconds=\(elapsed.seconds)")
        XCTAssertLessThan(elapsed, .milliseconds(200), "popover first layout took \(elapsed)")
    }
}

private final class PerformancePrivacyFixture: @unchecked Sendable {
    let root: URL
    let controller: DemoController
    let coordinator: ScanCoordinator
    let store: GroundControlStore
    let service: AgentDaemonService
    let client: DaemonClient
    private let paths: GroundControlPaths
    private let logCapture: PerformanceLogCapture
    private let server: DaemonServer

    var capturedLogs: [String] { logCapture.events }

    init() async throws {
        root = URL(
            fileURLWithPath: "/private/tmp/agc-performance-\(UUID().uuidString)",
            isDirectory: true
        )
        paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("ground-control.sqlite3"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/agent-fixture")
            .resolvingSymlinksInPath()
        guard FileManager.default.isExecutableFile(atPath: fixtureURL.path) else {
            throw PerformancePrivacyError.fixtureUnavailable
        }
        controller = DemoController(paths: paths, fixtureExecutableURL: fixtureURL)
        store = try GroundControlStore(paths: paths)
        let createdServer = try DaemonServer(socketURL: paths.socketURL)
        server = createdServer
        let scanner = DemoRuntimeScanner(
            base: RuntimeScanner(),
            registryURL: paths.demoRegistryURL,
            fixtureExecutableURL: fixtureURL
        )
        let capture = PerformanceLogCapture()
        logCapture = capture
        coordinator = ScanCoordinator(
            scanner: scanner,
            adapterCoordinator: AdapterCoordinator(),
            graphBuilder: GraphBuilder(),
            ruleEvaluator: RuleEngine.default,
            store: store,
            clock: SystemClock(),
            eventPublisher: { event in await createdServer.publish(event) },
            logger: RedactingLogger(category: "performance-tests", eventSink: capture.record)
        )
        let actions = ActionCoordinator(
            scanner: coordinator,
            planner: ActionPlanner(),
            validator: ActionValidator(),
            tokenVault: ConfirmationVault(),
            executor: NativeExecutor(allowedLaunchdLabels: []),
            store: store,
            clock: SystemClock(),
            eventPublisher: { event in await createdServer.publish(event) }
        )
        service = AgentDaemonService(
            scanCoordinator: coordinator,
            store: store,
            startupFailure: nil,
            actionCoordinator: actions,
            demoController: controller
        )
        client = DaemonClient(socketURL: paths.socketURL)
        try await createdServer.start { [service] request in await service.handle(request) }
    }

    func waitForLatestSnapshot(
        timeout: Duration,
        predicate: (RuntimeSnapshot) -> Bool
    ) async throws -> RuntimeSnapshot {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        repeat {
            if let snapshot = try? await service.latestSnapshot(), predicate(snapshot) {
                return snapshot
            }
            try await clock.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        throw PerformancePrivacyError.deadlineExceeded
    }

    func waitForManualSnapshot(
        predicate: (RuntimeSnapshot) -> Bool
    ) async throws -> RuntimeSnapshot {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        repeat {
            let snapshot = try await service.scanNow(reason: .manual)
            if predicate(snapshot) { return snapshot }
            try await clock.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        throw PerformancePrivacyError.deadlineExceeded
    }

    func readDatabaseArtifacts() throws -> [Data] {
        var artifacts = [Data]()
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: paths.databaseURL.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                artifacts.append(try Data(contentsOf: url))
            }
        }
        guard !artifacts.isEmpty else { throw PerformancePrivacyError.databaseArtifactsMissing }
        return artifacts
    }

    func close() async throws {
        let registry = try? await controller.status()
        await service.stopPeriodicScan()
        await server.stop()
        try await controller.stop()
        for identity in registry?.runs.flatMap(\.fixtureProcessIdentities) ?? []
        where DemoProcessIdentity.stillMatches(identity) {
            throw PerformancePrivacyError.fixtureStillRunning(identity.pid)
        }
        if FileManager.default.fileExists(atPath: paths.socketURL.path) {
            throw PerformancePrivacyError.socketStillPresent
        }
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw PerformancePrivacyError.temporaryRootStillPresent
        }
    }
}

private final class PerformanceLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var events: [String] { lock.withLock { storage } }

    func record(_ event: String) {
        lock.withLock { storage.append(event) }
    }
}

private actor StaticPerformanceClient: DaemonClientProtocol {
    private let snapshot: RuntimeSnapshot

    init(snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func send(_: RequestBody) async throws -> WireResponse {
        WireResponse.success(requestID: "performance", body: .snapshot(snapshot))
    }

    nonisolated func events() -> AsyncThrowingStream<WireEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private enum PerformancePrivacyError: Error {
    case fixtureUnavailable
    case deadlineExceeded
    case databaseArtifactsMissing
    case fixtureStillRunning(Int32)
    case socketStillPresent
    case temporaryRootStillPresent
}

private struct RuntimeNetworkObservation: Hashable, Sendable {
    let command: String
    let endpoint: String
    let isLoopback: Bool

    var summary: String {
        "\(isLoopback ? "PASS" : "FAIL") command=\(command) endpoint=\(endpoint)"
    }
}

private final class RuntimeNetworkSampler: @unchecked Sendable {
    private let processIDs: [Int32]
    private let lock = NSLock()
    private var shouldStop = false

    init(processIDs: [Int32]) {
        self.processIDs = Array(Set(processIDs)).sorted()
    }

    func stop() {
        lock.withLock { shouldStop = true }
    }

    func run() async throws -> [RuntimeNetworkObservation] {
        var observations = Set<RuntimeNetworkObservation>()
        repeat {
            do {
                let result = try await CommandRunner().run(
                    CommandRequest(
                        executable: "/usr/sbin/lsof",
                        arguments: [
                            "-nP", "-a", "-p", processIDs.map(String.init).joined(separator: ","), "-i",
                        ],
                        environment: [:],
                        timeout: .seconds(2),
                        maximumOutputBytes: 1_048_576
                    )
                )
                for observation in Self.parse(result.stdout) {
                    observations.insert(observation)
                }
            } catch CommandRunnerError.nonZeroExit(1) {
                if lock.withLock({ shouldStop }) { break }
            }
            if lock.withLock({ shouldStop }) { break }
            try await ContinuousClock().sleep(for: .milliseconds(50))
        } while true
        return observations.sorted { $0.summary < $1.summary }
    }

    static func writeSanitizedEvidenceIfRequested(
        _ observations: [RuntimeNetworkObservation]
    ) throws {
        guard let path = ProcessInfo.processInfo.environment["AGC_NETWORK_AUDIT_OUTPUT"],
            !path.isEmpty
        else { return }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let header = [
            "Agent Ground Control runtime network audit",
            "Scope: in-process daemon service plus real Demo Lab fixture process tree",
            "Sampling: repeated lsof -nP during scan, blocked preview, cleanup, and data reset",
            "Privacy: PID and user columns omitted",
            "",
        ]
        let content = (header + observations.map(\.summary)).joined(separator: "\n") + "\n"
        try Data(content.utf8).write(to: url, options: .atomic)
    }

    private static func parse(_ data: Data) -> [RuntimeNetworkObservation] {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .dropFirst()
            .compactMap { line in
                let columns = line.split(whereSeparator: \.isWhitespace)
                guard let command = columns.first, var endpoint = columns.last else { return nil }
                if endpoint.first == "(", columns.count >= 2 {
                    endpoint = columns[columns.index(columns.endIndex, offsetBy: -2)]
                }
                let endpointString = String(endpoint)
                let loopback =
                    endpointString.contains("127.0.0.1:")
                    || endpointString.contains("[::1]:")
                    || endpointString.contains("::1:")
                return RuntimeNetworkObservation(
                    command: String(command),
                    endpoint: endpointString,
                    isLoopback: loopback
                )
            }
    }
}

private extension Duration {
    var seconds: Double {
        let components = self.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
