import Darwin
import DemoLab
import Foundation
import GroundControlModel
import OwnershipGraph
import RuleEngine
import RuntimeObserver
import SystemSupport
import XCTest

@testable import AgentDaemonCore
@testable import DemoLab

final class DemoAuthorityTests: XCTestCase {
    func testPoisonRegistryCannotPromoteOrTerminateUnrelatedSameUIDProcess() async throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/agc-demo-authority-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try GroundControlPaths(
            databaseURL: root.appendingPathComponent("db"),
            runtimeDirectoryURL: root.appendingPathComponent("runtime", isDirectory: true),
            socketURL: root.appendingPathComponent("runtime/agentd.sock"),
            demoRegistryURL: root.appendingPathComponent("demo/registry.json")
        )
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/agent-fixture")
            .resolvingSymlinksInPath()
        try DemoFixtureAuthority(
            paths: paths,
            fixtureExecutableURL: fixtureURL
        ).prepareOwnedDirectory()
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        unrelated.standardOutput = FileHandle.nullDevice
        unrelated.standardError = FileHandle.nullDevice
        try unrelated.run()
        defer {
            if unrelated.isRunning { unrelated.terminate() }
            unrelated.waitUntilExit()
        }
        let identity = try DemoProcessIdentity.read(pid: unrelated.processIdentifier)
        let processObservation = ProcessObservation(
            identity: identity,
            resourceID: ResourceIdentity.process(identity),
            parentPID: getpid(),
            commandName: "sleep",
            cpuPercent: 0,
            residentBytes: 0,
            workingDirectory: nil
        )
        try DemoRegistryStore(url: paths.demoRegistryURL).write(
            DemoRegistry(runs: [
                DemoRegistryRun(
                    runID: RunID("demo:poison"),
                    fixtureProcessIdentities: [identity],
                    intendedLifecycle: .ended
                )
            ])
        )
        let observedAt = Date()
        let scanner = DemoRuntimeScanner(
            base: FixedRuntimeScanner(
                batch: ObservationBatch(
                    observedAt: observedAt,
                    processes: [processObservation],
                    ports: [],
                    services: [],
                    worktrees: [],
                    identities: [],
                    capabilityErrors: []
                )
            ),
            registryURL: paths.demoRegistryURL,
            fixtureExecutableURL: fixtureURL
        )

        let batch = await scanner.scan()
        let graph = try GraphBuilder().build(batch: batch, previous: nil)
        let findings = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: observedAt
        ).findings
        let controller = DemoController(paths: paths, fixtureExecutableURL: fixtureURL)
        try await controller.stop()

        XCTAssertTrue(batch.identities.filter { $0.agentKind == .demo }.isEmpty)
        XCTAssertTrue(findings.isEmpty)
        XCTAssertTrue(DemoProcessIdentity.stillMatches(identity))
    }
}

private struct FixedRuntimeScanner: RuntimeScanning {
    let batch: ObservationBatch

    func scan() async -> ObservationBatch { batch }
}
