import Foundation
import GroundControlModel
import XCTest

@testable import RuleEngine

final class RunStateTests: XCTestCase {
    func testUnavailableLifecycleIsUnknown() {
        let graph = RuleTestFixtures.singleProcessGraph(lifecycle: .unavailable)

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[RunID("codex:A")], .unknown)
    }

    func testContradictoryEvidenceOutranksLiveServiceFailure() {
        let run = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let service = RuleTestFixtures.service(id: "service:codex", status: "loaded")
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.service(service)],
            edges: [RuleTestFixtures.edge(run: run.id, resource: service.id, confidence: .unknown)]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[run.id], .unknown)
    }

    func testLiveRunWithFailedRequiredServiceIsUnhealthy() {
        let run = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let service = RuleTestFixtures.service(id: "service:codex", status: "loaded")
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.service(service)],
            edges: [RuleTestFixtures.edge(run: run.id, resource: service.id)]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[run.id], .unhealthy)
    }

    func testLiveRunsSharingAListeningPortAreUnhealthy() {
        let graph = RuleTestFixtures.portConflict

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[RunID("codex:A")], .unhealthy)
        XCTAssertEqual(result.runStates[RunID("hermes:B")], .unhealthy)
    }

    func testEndedRunWithSurvivingCorroboratedBrowserIsOrphaned() {
        let graph = RuleTestFixtures.endedHermesWithBrowser

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[RunID("hermes:H-18")], .orphaned)
        XCTAssertEqual(result.findings.map(\.kind), [.orphanBrowser])
    }

    func testLiveRunAboveCPUThresholdIsActive() {
        let graph = RuleTestFixtures.singleProcessGraph(lifecycle: .live, cpuPercent: 0.51)

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[RunID("codex:A")], .active)
        XCTAssertFalse(result.findings.contains { $0.actionability == .eligible })
    }

    func testLiveRunWithActivePortIsActiveEvenAtZeroCPU() {
        let run = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let port = RuleTestFixtures.port()
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.port(port)],
            edges: [RuleTestFixtures.edge(run: run.id, resource: port.id)]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[run.id], .active)
    }

    func testOtherwiseLiveRunAtCPUThresholdIsIdle() {
        let graph = RuleTestFixtures.singleProcessGraph(lifecycle: .live, cpuPercent: 0.5)

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates[RunID("codex:A")], .idle)
    }

    func testUnknownIdentityNeverBecomesOrphanedFromNameMatch() {
        let result = RuleEngine.default.evaluate(
            graph: RuleTestFixtures.heuristicChrome,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.runStates.values.first, .unknown)
        XCTAssertFalse(result.findings.contains { $0.actionability == .eligible })
    }
}

enum RuleTestFixtures {
    static let now = Date(timeIntervalSince1970: 1_768_000_200)

    static func evidence(
        source: String = "fixture",
        key: String = "ownership",
        confidence: ConfidenceTier = .verified
    ) -> EvidenceReference {
        EvidenceReference(source: source, key: key, confidence: confidence, observedAt: now)
    }

    static func run(
        id: String,
        lifecycle: RunLifecycle,
        kind: AgentKind = .codex,
        resourceIDs: [ResourceID] = []
    ) -> AgentRun {
        AgentRun(
            id: RunID(id),
            agentKind: kind,
            externalID: id.split(separator: ":").last.map(String.init),
            displayName: id,
            lifecycle: lifecycle,
            state: .unknown,
            startedAt: Date(timeIntervalSince1970: 10),
            lastObservedAt: now,
            workingDirectory: "/repo",
            resourceIDs: resourceIDs,
            findingIDs: [],
            capability: .available
        )
    }

    static func process(id: String = "process:A", cpuPercent: Double = 0) -> ProcessResource {
        ProcessResource(
            id: ResourceID(id),
            identity: ProcessIdentity(
                uid: 501,
                pid: id == "process:B" ? 42 : 41,
                startedAt: Date(timeIntervalSince1970: id == "process:B" ? 12 : 11),
                executablePath: "/usr/local/bin/node"
            ),
            parentPID: 1,
            commandName: "node",
            cpuPercent: cpuPercent,
            residentBytes: 1_024,
            workingDirectory: "/repo"
        )
    }

    static func browser(processID: ResourceID = ResourceID("process:browser")) -> BrowserResource {
        BrowserResource(
            id: ResourceID("browser:\(processID.rawValue)"),
            processID: processID,
            family: "chrome",
            externalSessionID: nil
        )
    }

    static func port() -> PortResource {
        PortResource(
            id: ResourceID("port:tcp:127.0.0.1:3000"),
            transport: "tcp",
            localAddress: "127.0.0.1",
            port: 3000,
            ownerProcessID: ResourceID("process:A")
        )
    }

    static func service(id: String, status: String) -> ServiceResource {
        ServiceResource(id: ResourceID(id), label: id, status: status, ownerPID: nil)
    }

    static func worktree(id: String = "worktree:dirty", isDirty: Bool = true) -> WorktreeResource {
        WorktreeResource(id: ResourceID(id), rootPath: "/repo", isDirty: isDirty)
    }

    static func edge(
        run: RunID,
        resource: ResourceID,
        kind: String = "ownedBy",
        confidence: ConfidenceTier = .verified,
        source: String = "fixture"
    ) -> OwnershipEdge {
        OwnershipEdge(
            runID: run,
            resourceID: resource,
            kind: kind,
            confidence: confidence,
            evidence: [evidence(source: source, confidence: confidence)]
        )
    }

    static func singleProcessGraph(
        lifecycle: RunLifecycle,
        cpuPercent: Double = 0,
        processID: String = "process:A"
    ) -> ResourceOwnershipGraph {
        let process = process(id: processID, cpuPercent: cpuPercent)
        let run = run(id: "codex:A", lifecycle: lifecycle, resourceIDs: [process.id])
        return ResourceOwnershipGraph(
            runs: [run],
            resources: [.process(process)],
            edges: [edge(run: run.id, resource: process.id, kind: "identityMatches")]
        )
    }

    static var endedHermesWithBrowser: ResourceOwnershipGraph {
        let process = process(id: "process:browser")
        let browser = browser(processID: process.id)
        let run = run(
            id: "hermes:H-18",
            lifecycle: .ended,
            kind: .hermes,
            resourceIDs: [process.id, browser.id]
        )
        return ResourceOwnershipGraph(
            runs: [run],
            resources: [.process(process), .browser(browser)],
            edges: [
                edge(
                    run: run.id,
                    resource: browser.id,
                    confidence: .corroborated,
                    source: "process_parent"
                )
            ]
        )
    }

    static var heuristicChrome: ResourceOwnershipGraph {
        let process = process(id: "process:browser")
        let browser = browser(processID: process.id)
        let run = run(
            id: "generic:chrome",
            lifecycle: .ended,
            kind: .generic,
            resourceIDs: [browser.id]
        )
        return ResourceOwnershipGraph(
            runs: [run],
            resources: [.process(process), .browser(browser)],
            edges: [edge(run: run.id, resource: browser.id, confidence: .heuristic)]
        )
    }

    static var portConflict: ResourceOwnershipGraph {
        let port = port()
        let codex = run(id: "codex:A", lifecycle: .live, resourceIDs: [port.id])
        let hermes = run(
            id: "hermes:B",
            lifecycle: .live,
            kind: .hermes,
            resourceIDs: [port.id]
        )
        return ResourceOwnershipGraph(
            runs: [hermes, codex],
            resources: [.port(port)],
            edges: [
                edge(run: hermes.id, resource: port.id, kind: "listensOn", source: "lsof"),
                edge(run: codex.id, resource: port.id, kind: "listensOn", source: "lsof"),
            ]
        )
    }
}
