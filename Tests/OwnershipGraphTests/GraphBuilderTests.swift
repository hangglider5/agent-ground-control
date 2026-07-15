import Foundation
import GroundControlModel
import RuntimeObserver
import XCTest

@testable import OwnershipGraph

final class GraphBuilderTests: XCTestCase {
    func testOfficialIdentityAndProcessAncestryCreateVerifiedOwnership() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let browserProcess = GraphTestFixtures.process(
            pid: 41,
            startedAt: 11,
            executable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            parentPID: 40,
            workingDirectory: "/repo"
        )
        let batch = GraphTestFixtures.batch(
            processes: [browserProcess, root],
            identities: [GraphTestFixtures.official(root: root)]
        )

        let graph = try GraphBuilder().build(batch: batch, previous: nil)

        let browserProcessID = ResourceIdentity.process(browserProcess.identity)
        let browserID = ResourceIdentity.browser(processID: browserProcessID)
        let browser = try XCTUnwrap(graph.resources.first { $0.id == browserID })
        let edge = try XCTUnwrap(graph.edges.first { $0.resourceID == browser.id })
        XCTAssertEqual(edge.runID, RunID("codex:thr_123"))
        XCTAssertEqual(edge.confidence, .verified)
        XCTAssertEqual(edge.evidence.map(\.source), ["codex", "process_parent"])
        XCTAssertEqual(graph.runs.first?.lifecycle, .live)
        XCTAssertEqual(graph.runs.first?.state, .unknown)
    }

    func testCanonicalResourceIdentitiesUseExactPrefixesAndNormalizedInputs() {
        let identity = ProcessIdentity(
            uid: 501,
            pid: 42,
            startedAt: Date(timeIntervalSince1970: 10),
            executablePath: "/usr/local/bin/codex"
        )

        XCTAssertEqual(
            ResourceIdentity.process(identity),
            ResourceID("process:74ffb3af401c4f0546eca226e8c5ecbc6ae124b89cb99f52107d09bd670679a3")
        )
        XCTAssertEqual(
            ResourceIdentity.port(transport: "TCP", address: "[::1]", port: 3000),
            ResourceID("port:tcp:::1:3000")
        )
        XCTAssertEqual(
            ResourceIdentity.service(label: "ai.openclaw.gateway"),
            ResourceID("service:ai.openclaw.gateway")
        )
        XCTAssertEqual(
            ResourceIdentity.browser(processID: ResourceID("process:abc")),
            ResourceID("browser:process:abc")
        )
        XCTAssertTrue(ResourceIdentity.worktree(rootPath: "/repo/../repo").rawValue.hasPrefix("worktree:"))
    }

    func testPortsAttachByExactObservedOwnerAndWorktreeChoosesLongestContainingRoot() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo/sub/package"
        )
        let batch = GraphTestFixtures.batch(
            processes: [root],
            ports: [
                PortObservation(
                    transport: "TCP",
                    localAddress: "LOCALHOST",
                    port: 3000,
                    ownerProcessID: root.resourceID
                )
            ],
            worktrees: [
                WorktreeObservation(rootPath: "/repo", isDirty: false, sourceProcessIDs: []),
                WorktreeObservation(rootPath: "/repo/sub", isDirty: true, sourceProcessIDs: []),
            ],
            identities: [GraphTestFixtures.official(root: root)]
        )

        let graph = try GraphBuilder().build(batch: batch, previous: nil)

        let portID = ResourceID("port:tcp:localhost:3000")
        XCTAssertEqual(graph.edges.first { $0.resourceID == portID }?.runID, RunID("codex:thr_123"))
        let nested = ResourceIdentity.worktree(rootPath: "/repo/sub")
        let outer = ResourceIdentity.worktree(rootPath: "/repo")
        XCTAssertEqual(graph.edges.first { $0.resourceID == nested }?.runID, RunID("codex:thr_123"))
        XCTAssertFalse(graph.edges.contains { $0.resourceID == outer })
    }

    func testNoOfficialIdentityCreatesGenericRunFromStableRootIdentity() throws {
        let process = GraphTestFixtures.process(
            pid: 80,
            startedAt: 50,
            executable: "/usr/local/bin/node",
            parentPID: 1,
            workingDirectory: "/repo"
        )

        let first = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [process]),
            previous: nil
        )
        let replay = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [process]),
            previous: nil
        )

        XCTAssertEqual(first, replay)
        XCTAssertEqual(first.runs.count, 1)
        XCTAssertEqual(first.runs[0].agentKind, .generic)
        XCTAssertEqual(first.runs[0].lifecycle, .live)
        XCTAssertTrue(first.runs[0].id.rawValue.hasPrefix("generic:"))
        XCTAssertEqual(first.edges.first?.confidence, .verified)
    }

    func testLogicalOwnershipRelationMergesAndSortsEvidenceOnce() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let identity = AgentIdentityObservation(
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex",
            lifecycle: .live,
            rootProcessIdentity: root.identity,
            workingDirectory: "/repo",
            evidence: [
                GraphTestFixtures.evidence(source: "z_adapter", key: "thread"),
                GraphTestFixtures.evidence(source: "a_adapter", key: "thread"),
                GraphTestFixtures.evidence(source: "a_adapter", key: "thread"),
            ]
        )

        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [root], identities: [identity]),
            previous: nil
        )

        XCTAssertEqual(graph.edges.count, 1)
        XCTAssertEqual(graph.edges[0].evidence.map(\.source), ["a_adapter", "z_adapter"])
    }

    func testContradictoryOfficialClaimsBecomeUnknownWithoutLosingEvidence() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let claims = [
            GraphTestFixtures.official(root: root),
            AgentIdentityObservation(
                agentKind: .hermes,
                externalID: "H-18",
                displayName: "Hermes",
                lifecycle: .live,
                rootProcessIdentity: root.identity,
                workingDirectory: "/repo",
                evidence: [GraphTestFixtures.evidence(source: "hermes", key: "H-18")]
            ),
        ]

        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [root], identities: claims),
            previous: nil
        )

        let processID = ResourceIdentity.process(root.identity)
        let edges = graph.edges.filter { $0.resourceID == processID }
        XCTAssertEqual(edges.map(\.runID), [RunID("codex:thr_123"), RunID("hermes:H-18")])
        XCTAssertEqual(edges.map(\.confidence), [.unknown, .unknown])
        XCTAssertTrue(edges.allSatisfy { !$0.evidence.isEmpty })
    }

    func testSingleNameMatchRemainsHeuristicDespiteVerifiedRunIdentity() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [root],
                services: [ServiceObservation(label: "codex.helper", status: "loaded", ownerPID: nil)],
                identities: [GraphTestFixtures.official(root: root)]
            ),
            previous: nil
        )

        let edge = try XCTUnwrap(
            graph.edges.first { $0.resourceID == ResourceIdentity.service(label: "codex.helper") }
        )
        XCTAssertEqual(edge.confidence, .heuristic)
    }

    func testIndependentAdapterAndProcessPathsCorroborateWorktreeOwnership() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo/package"
        )
        let identity = AgentIdentityObservation(
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex",
            lifecycle: .live,
            rootProcessIdentity: root.identity,
            workingDirectory: "/repo/project",
            evidence: [GraphTestFixtures.evidence(source: "codex", key: "thr_123")]
        )
        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [root],
                worktrees: [
                    WorktreeObservation(rootPath: "/repo", isDirty: false, sourceProcessIDs: [])
                ],
                identities: [identity]
            ),
            previous: nil
        )

        let edge = try XCTUnwrap(
            graph.edges.first { $0.resourceID == ResourceIdentity.worktree(rootPath: "/repo") }
        )
        XCTAssertEqual(edge.confidence, .corroborated)
        XCTAssertEqual(
            edge.evidence.filter { $0.confidence == .heuristic }.map(\.source),
            ["run_working_directory", "worktree_path"]
        )
    }

    func testShuffledDuplicateWorktreeObservationsMergeDeterministically() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo/package"
        )
        let observations = [
            WorktreeObservation(rootPath: "/repo", isDirty: false, sourceProcessIDs: []),
            WorktreeObservation(
                rootPath: "/repo/./",
                isDirty: true,
                sourceProcessIDs: [root.resourceID]
            ),
        ]
        let identity = GraphTestFixtures.official(root: root)

        let first = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [root],
                worktrees: observations,
                identities: [identity]
            ),
            previous: nil
        )
        let replay = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [root],
                worktrees: Array(observations.reversed()),
                identities: [identity]
            ),
            previous: nil
        )

        XCTAssertEqual(first, replay)
        let worktreeID = ResourceIdentity.worktree(rootPath: "/repo")
        guard case .worktree(let worktree) = first.resources.first(where: { $0.id == worktreeID }) else {
            return XCTFail("missing canonical worktree")
        }
        XCTAssertTrue(worktree.isDirty)
        XCTAssertEqual(first.edges.first { $0.resourceID == worktreeID }?.confidence, .verified)
    }

    func testShuffledDuplicateProcessSamplesChooseOneDeterministically() throws {
        let sample = GraphTestFixtures.process(
            pid: 80,
            startedAt: 50,
            executable: "/usr/local/bin/node",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let duplicate = ProcessObservation(
            identity: sample.identity,
            resourceID: sample.resourceID,
            parentPID: 99,
            commandName: sample.commandName,
            cpuPercent: 2,
            residentBytes: 2_048,
            workingDirectory: sample.workingDirectory
        )

        let first = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [sample, duplicate]),
            previous: nil
        )
        let replay = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [duplicate, sample]),
            previous: nil
        )

        XCTAssertEqual(first, replay)
        guard case .process(let process) = first.resources.first else {
            return XCTFail("missing canonical process")
        }
        XCTAssertEqual(process.parentPID, 1)
        XCTAssertEqual(process.cpuPercent, 0)
    }

    func testConflictingDuplicateIdentityLifecycleBecomesUnavailableDeterministically() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let live = AgentIdentityObservation(
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex",
            lifecycle: .live,
            rootProcessIdentity: root.identity,
            workingDirectory: "/repo",
            evidence: [GraphTestFixtures.evidence(source: "codex_a", key: "thr_123")]
        )
        let ended = AgentIdentityObservation(
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex",
            lifecycle: .ended,
            rootProcessIdentity: root.identity,
            workingDirectory: "/repo",
            evidence: [GraphTestFixtures.evidence(source: "codex_b", key: "thr_123")]
        )

        let first = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [root], identities: [live, ended]),
            previous: nil
        )
        let replay = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [root], identities: [ended, live]),
            previous: nil
        )

        XCTAssertEqual(first, replay)
        XCTAssertEqual(first.runs.first?.lifecycle, .unavailable)
        XCTAssertEqual(first.edges.first?.evidence.map(\.source), ["codex_a", "codex_b"])
    }

    func testSameStableBrowserCanRetainPreviousOwnershipAfterConfirmedRunEnd() throws {
        let root = GraphTestFixtures.process(
            pid: 40,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )
        let browser = GraphTestFixtures.process(
            pid: 41,
            startedAt: 11,
            executable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            parentPID: 40,
            workingDirectory: "/repo"
        )
        let liveBatch = GraphTestFixtures.batch(
            processes: [root, browser],
            identities: [GraphTestFixtures.official(root: root)]
        )
        let previous = try GraphBuilder().build(batch: liveBatch, previous: nil)
        let endedIdentity = GraphTestFixtures.official(root: root, lifecycle: .ended)
        let survivingBrowser = GraphTestFixtures.process(
            pid: 41,
            startedAt: 11,
            executable: browser.identity.executablePath,
            parentPID: 1,
            workingDirectory: "/repo"
        )

        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [survivingBrowser],
                identities: [endedIdentity]
            ),
            previous: previous
        )

        let browserID = ResourceIdentity.browser(processID: ResourceIdentity.process(browser.identity))
        let edge = try XCTUnwrap(graph.edges.first { $0.resourceID == browserID })
        XCTAssertEqual(edge.runID, RunID("codex:thr_123"))
        XCTAssertGreaterThanOrEqual(edge.confidence, .corroborated)
        XCTAssertEqual(graph.runs.first?.lifecycle, .ended)
    }
}

enum GraphTestFixtures {
    static let now = Date(timeIntervalSince1970: 1_768_000_100)

    static func evidence(
        source: String,
        key: String,
        confidence: ConfidenceTier = .verified
    ) -> EvidenceReference {
        EvidenceReference(source: source, key: key, confidence: confidence, observedAt: now)
    }

    static func process(
        pid: Int32,
        startedAt: TimeInterval,
        executable: String,
        parentPID: Int32,
        workingDirectory: String?,
        cpuPercent: Double = 0
    ) -> ProcessObservation {
        let identity = ProcessIdentity(
            uid: 501,
            pid: pid,
            startedAt: Date(timeIntervalSince1970: startedAt),
            executablePath: executable
        )
        return ProcessObservation(
            identity: identity,
            resourceID: ResourceID("observer:\(pid):\(Int(startedAt))"),
            parentPID: parentPID,
            commandName: URL(fileURLWithPath: executable).lastPathComponent,
            cpuPercent: cpuPercent,
            residentBytes: 1_024,
            workingDirectory: workingDirectory
        )
    }

    static func official(
        root: ProcessObservation,
        lifecycle: RunLifecycle = .live
    ) -> AgentIdentityObservation {
        AgentIdentityObservation(
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex",
            lifecycle: lifecycle,
            rootProcessIdentity: root.identity,
            workingDirectory: root.workingDirectory,
            evidence: [evidence(source: "codex", key: "thr_123")]
        )
    }

    static func batch(
        processes: [ProcessObservation],
        ports: [PortObservation] = [],
        services: [ServiceObservation] = [],
        worktrees: [WorktreeObservation] = [],
        identities: [AgentIdentityObservation] = []
    ) -> ObservationBatch {
        ObservationBatch(
            observedAt: now,
            processes: processes,
            ports: ports,
            services: services,
            worktrees: worktrees,
            identities: identities,
            capabilityErrors: []
        )
    }
}
