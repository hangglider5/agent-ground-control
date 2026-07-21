import GroundControlModel
import RuntimeObserver
import XCTest

@testable import OwnershipGraph

final class PIDReuseTests: XCTestCase {
    func testSamePIDWithDifferentStartTimeDoesNotInheritOwnership() throws {
        let oldProcess = GraphTestFixtures.process(
            pid: 42,
            startedAt: 10,
            executable: "/bin/old",
            parentPID: 1,
            workingDirectory: "/old"
        )
        let oldProcessID = ResourceIdentity.process(oldProcess.identity)
        let previousRun = AgentRun(
            id: RunID("codex:old"),
            agentKind: .codex,
            externalID: "old",
            displayName: "Old Codex",
            lifecycle: .live,
            state: .active,
            startedAt: oldProcess.identity.startedAt,
            lastObservedAt: GraphTestFixtures.now,
            workingDirectory: "/old",
            resourceIDs: [oldProcessID],
            findingIDs: [],
            capability: .available
        )
        let previous = ResourceOwnershipGraph(
            runs: [previousRun],
            resources: [
                .process(
                    ProcessResource(
                        id: oldProcessID,
                        identity: oldProcess.identity,
                        parentPID: 1,
                        commandName: "old",
                        cpuPercent: 0,
                        residentBytes: 1_024,
                        workingDirectory: "/old"
                    ))
            ],
            edges: [
                OwnershipEdge(
                    runID: previousRun.id,
                    resourceID: oldProcessID,
                    kind: "identityMatches",
                    confidence: .verified,
                    evidence: [GraphTestFixtures.evidence(source: "codex", key: "old")]
                )
            ]
        )
        let reused = GraphTestFixtures.process(
            pid: 42,
            startedAt: 20,
            executable: "/bin/new",
            parentPID: 1,
            workingDirectory: "/new"
        )

        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(processes: [reused]),
            previous: previous
        )

        XCTAssertFalse(graph.edges.contains { $0.runID == RunID("codex:old") })
        XCTAssertFalse(graph.resources.contains { $0.id == oldProcessID })
        XCTAssertTrue(graph.resources.contains { $0.id == ResourceIdentity.process(reused.identity) })
    }

    func testParentWalkStopsWhenParentIdentityIsMissingFromSnapshot() throws {
        let child = GraphTestFixtures.process(
            pid: 43,
            startedAt: 21,
            executable: "/usr/local/bin/node",
            parentPID: 42,
            workingDirectory: "/repo"
        )
        let missingRoot = GraphTestFixtures.process(
            pid: 42,
            startedAt: 20,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/repo"
        )

        let graph = try GraphBuilder().build(
            batch: GraphTestFixtures.batch(
                processes: [child],
                identities: [GraphTestFixtures.official(root: missingRoot)]
            ),
            previous: nil
        )

        let childID = ResourceIdentity.process(child.identity)
        XCTAssertFalse(
            graph.edges.contains {
                $0.runID == RunID("codex:thr_123") && $0.resourceID == childID
            })
    }

    func testPIDReuseDoesNotRetainPriorPortOrServiceOwnership() throws {
        let oldProcess = GraphTestFixtures.process(
            pid: 42,
            startedAt: 10,
            executable: "/usr/local/bin/codex",
            parentPID: 1,
            workingDirectory: "/old"
        )
        let oldBatch = GraphTestFixtures.batch(
            processes: [oldProcess],
            ports: [
                PortObservation(
                    transport: "tcp",
                    localAddress: "127.0.0.1",
                    port: 3000,
                    ownerProcessID: oldProcess.resourceID
                )
            ],
            services: [
                ServiceObservation(label: "codex.helper", status: "running", ownerPID: 42)
            ],
            identities: [GraphTestFixtures.official(root: oldProcess)]
        )
        let previous = try GraphBuilder().build(batch: oldBatch, previous: nil)
        let reused = GraphTestFixtures.process(
            pid: 42,
            startedAt: 20,
            executable: "/usr/local/bin/node",
            parentPID: 1,
            workingDirectory: "/new"
        )
        let currentBatch = GraphTestFixtures.batch(
            processes: [reused],
            ports: [
                PortObservation(
                    transport: "tcp",
                    localAddress: "127.0.0.1",
                    port: 3000,
                    ownerProcessID: reused.resourceID
                )
            ],
            services: [
                ServiceObservation(label: "codex.helper", status: "running", ownerPID: 42)
            ]
        )

        let graph = try GraphBuilder().build(batch: currentBatch, previous: previous)

        let oldRunID = RunID("codex:thr_123")
        XCTAssertFalse(
            graph.edges.contains {
                $0.runID == oldRunID
                    && ($0.resourceID == ResourceID("port:tcp:127.0.0.1:3000")
                        || $0.resourceID == ResourceID("service:codex.helper"))
            }
        )
    }
}
