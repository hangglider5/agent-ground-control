import Foundation
import GroundControlModel
import XCTest

@testable import RuleEngine

final class FindingRuleTests: XCTestCase {
    func testTwoRunsListeningOnSamePortCreateOneStableConflict() throws {
        let result = RuleEngine.default.evaluate(
            graph: RuleTestFixtures.portConflict,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1)
        XCTAssertEqual(finding.kind, .portOwnershipConflict)
        XCTAssertEqual(finding.runIDs, [RunID("codex:A"), RunID("hermes:B")])
        XCTAssertEqual(finding.resourceIDs, [ResourceID("port:tcp:127.0.0.1:3000")])
        XCTAssertEqual(
            finding.id,
            FindingID("finding:56c84cbad661a8d173fb5e543548ffa9194ab603c57a25516c836082ea57170a")
        )
        XCTAssertEqual(finding.ruleVersion, "port-conflict/v1")
        XCTAssertEqual(finding.actionability, .blocked)
    }

    func testOrphanProcessRuleEmitsEligibleVersionedFinding() throws {
        let result = RuleEngine.default.evaluate(
            graph: RuleTestFixtures.singleProcessGraph(lifecycle: .ended),
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        let finding = try XCTUnwrap(result.findings.first { $0.kind == .orphanProcessTree })
        XCTAssertEqual(finding.ruleVersion, "orphan-process/v1")
        XCTAssertEqual(finding.actionability, .eligible)
        XCTAssertEqual(finding.severity, .warning)
    }

    func testOrphanBrowserRuleDoesNotDuplicateBackingProcessFinding() throws {
        let result = RuleEngine.default.evaluate(
            graph: RuleTestFixtures.endedHermesWithBrowser,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(result.findings.map(\.kind), [.orphanBrowser])
        XCTAssertEqual(result.findings.first?.ruleVersion, "orphan-browser/v1")
        XCTAssertEqual(result.findings.first?.actionability, .eligible)
    }

    func testLoadedServiceOnLiveRunCreatesBlockedStaleServiceFinding() throws {
        let run = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let service = RuleTestFixtures.service(id: "service:codex", status: "loaded")
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.service(service)],
            edges: [RuleTestFixtures.edge(run: run.id, resource: service.id, kind: "managedBy")]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .staleAgentService)
        XCTAssertEqual(finding.ruleVersion, "stale-service/v1")
        XCTAssertEqual(finding.actionability, .blocked)
    }

    func testConflictingClaimsCreateBlockedOwnershipAmbiguousFinding() throws {
        let process = RuleTestFixtures.process()
        let codex = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let hermes = RuleTestFixtures.run(id: "hermes:B", lifecycle: .live, kind: .hermes)
        let graph = ResourceOwnershipGraph(
            runs: [hermes, codex],
            resources: [.process(process)],
            edges: [
                RuleTestFixtures.edge(
                    run: codex.id,
                    resource: process.id,
                    confidence: .unknown,
                    source: "codex"
                ),
                RuleTestFixtures.edge(
                    run: hermes.id,
                    resource: process.id,
                    confidence: .unknown,
                    source: "hermes"
                ),
            ]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .ownershipAmbiguous)
        XCTAssertEqual(finding.ruleVersion, "ownership-ambiguous/v1")
        XCTAssertEqual(finding.actionability, .blocked)
        XCTAssertEqual(finding.runIDs, [codex.id, hermes.id])
    }

    func testDirtyWorktreeRiskAttachesOnlyToCleanupCandidateAndIsNeverEligible() throws {
        let process = RuleTestFixtures.process()
        let dirty = RuleTestFixtures.worktree()
        let run = RuleTestFixtures.run(
            id: "codex:A",
            lifecycle: .ended,
            resourceIDs: [process.id, dirty.id]
        )
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.worktree(dirty), .process(process)],
            edges: [
                RuleTestFixtures.edge(run: run.id, resource: process.id, kind: "identityMatches"),
                RuleTestFixtures.edge(run: run.id, resource: dirty.id, kind: "usesWorktree"),
            ]
        )

        let result = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        let risk = try XCTUnwrap(result.findings.first { $0.kind == .dirtyWorktreeRisk })
        XCTAssertEqual(risk.ruleVersion, "dirty-worktree-risk/v1")
        XCTAssertEqual(risk.actionability, .blocked)
        XCTAssertEqual(risk.resourceIDs, [process.id, dirty.id].sorted { $0.rawValue < $1.rawValue })
        let cleanup = try XCTUnwrap(result.findings.first { $0.kind == .orphanProcessTree })
        XCTAssertEqual(cleanup.actionability, .blocked)

        let liveGraph = ResourceOwnershipGraph(
            runs: [RuleTestFixtures.run(id: "codex:A", lifecycle: .live)],
            resources: [.worktree(dirty)],
            edges: [RuleTestFixtures.edge(run: RunID("codex:A"), resource: dirty.id)]
        )
        let liveResult = RuleEngine.default.evaluate(
            graph: liveGraph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )
        XCTAssertFalse(liveResult.findings.contains { $0.kind == .dirtyWorktreeRisk })
    }

    func testEveryFindingCarriesEvidenceAndObservationTimes() {
        let graphs = [
            RuleTestFixtures.singleProcessGraph(lifecycle: .ended),
            RuleTestFixtures.endedHermesWithBrowser,
            RuleTestFixtures.portConflict,
        ]
        let findings = graphs.flatMap {
            RuleEngine.default.evaluate(
                graph: $0,
                previousFindings: [],
                now: RuleTestFixtures.now
            ).findings
        }

        XCTAssertFalse(findings.isEmpty)
        XCTAssertTrue(findings.allSatisfy { !$0.evidence.isEmpty })
        XCTAssertTrue(findings.allSatisfy { $0.firstObservedAt == RuleTestFixtures.now })
        XCTAssertTrue(findings.allSatisfy { $0.lastObservedAt == RuleTestFixtures.now })
    }

    func testStableFindingIDPreservesDismissalAndFirstObservedTime() throws {
        let graph = RuleTestFixtures.singleProcessGraph(lifecycle: .ended)
        let original = try XCTUnwrap(
            RuleEngine.default.evaluate(
                graph: graph,
                previousFindings: [],
                now: RuleTestFixtures.now
            ).findings.first
        )
        let oldFirstObserved = RuleTestFixtures.now.addingTimeInterval(-300)
        let dismissed = Finding(
            id: original.id,
            kind: original.kind,
            severity: original.severity,
            actionability: original.actionability,
            runIDs: original.runIDs,
            resourceIDs: original.resourceIDs,
            ruleVersion: original.ruleVersion,
            evidence: original.evidence,
            firstObservedAt: oldFirstObserved,
            lastObservedAt: RuleTestFixtures.now.addingTimeInterval(-60),
            dismissed: true
        )
        let later = RuleTestFixtures.now.addingTimeInterval(60)

        let replay = try XCTUnwrap(
            RuleEngine.default.evaluate(
                graph: graph,
                previousFindings: [dismissed],
                now: later
            ).findings.first
        )

        XCTAssertEqual(replay.id, original.id)
        XCTAssertEqual(replay.firstObservedAt, oldFirstObserved)
        XCTAssertEqual(replay.lastObservedAt, later)
        XCTAssertTrue(replay.dismissed)
    }

    func testStableFindingIDDoesNotPreserveDismissalWhenMaterialEvidenceChanges() throws {
        let oldEngine = RuleEngine(rules: [FixedEvidenceRule(key: "process:old")])
        let old = try XCTUnwrap(
            oldEngine.evaluate(
                graph: ResourceOwnershipGraph(runs: [], resources: [], edges: []),
                previousFindings: [],
                now: RuleTestFixtures.now
            ).findings.first
        )
        var dismissed = old
        dismissed.dismissed = true

        let changed = try XCTUnwrap(
            RuleEngine(rules: [FixedEvidenceRule(key: "process:new")]).evaluate(
                graph: ResourceOwnershipGraph(runs: [], resources: [], edges: []),
                previousFindings: [dismissed],
                now: RuleTestFixtures.now.addingTimeInterval(30)
            ).findings.first
        )

        XCTAssertEqual(changed.id, old.id)
        XCTAssertFalse(changed.dismissed)
    }

    func testMaterialResourceChangeCreatesNewUndismissedFinding() throws {
        let oldGraph = RuleTestFixtures.singleProcessGraph(
            lifecycle: .ended,
            processID: "process:A"
        )
        let old = try XCTUnwrap(
            RuleEngine.default.evaluate(
                graph: oldGraph,
                previousFindings: [],
                now: RuleTestFixtures.now
            ).findings.first
        )
        let dismissed = Finding(
            id: old.id,
            kind: old.kind,
            severity: old.severity,
            actionability: old.actionability,
            runIDs: old.runIDs,
            resourceIDs: old.resourceIDs,
            ruleVersion: old.ruleVersion,
            evidence: old.evidence,
            firstObservedAt: RuleTestFixtures.now,
            lastObservedAt: RuleTestFixtures.now,
            dismissed: true
        )
        let later = RuleTestFixtures.now.addingTimeInterval(60)
        let changedGraph = RuleTestFixtures.singleProcessGraph(
            lifecycle: .ended,
            processID: "process:B"
        )

        let changed = try XCTUnwrap(
            RuleEngine.default.evaluate(
                graph: changedGraph,
                previousFindings: [dismissed],
                now: later
            ).findings.first
        )

        XCTAssertNotEqual(changed.id, old.id)
        XCTAssertEqual(changed.firstObservedAt, later)
        XCTAssertFalse(changed.dismissed)
    }

    func testFindingOrderingAndIDsAreStableAcrossShuffledGraphInput() {
        let graph = RuleTestFixtures.portConflict
        let shuffled = ResourceOwnershipGraph(
            runs: Array(graph.runs.reversed()),
            resources: Array(graph.resources.reversed()),
            edges: Array(graph.edges.reversed())
        )

        let first = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )
        let replay = RuleEngine.default.evaluate(
            graph: shuffled,
            previousFindings: [],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(first.findings.map(\.id), replay.findings.map(\.id))
        XCTAssertEqual(first.findings.map(\.kind), replay.findings.map(\.kind))
    }

    func testCleanupEligibilityIsReconciledAgainstEveryGlobalBlocker() throws {
        let target = RuleTestFixtures.process(id: "process:target")
        let shared = RuleTestFixtures.process(id: "process:B")
        let uncertain = RuleTestFixtures.worktree(id: "worktree:uncertain", isDirty: false)
        let dirty = RuleTestFixtures.worktree(id: "worktree:dirty", isDirty: true)
        let port = RuleTestFixtures.port()
        let ended = RuleTestFixtures.run(id: "codex:A", lifecycle: .ended)
        let other = RuleTestFixtures.run(id: "hermes:B", lifecycle: .live, kind: .hermes)
        let targetEdge = RuleTestFixtures.edge(
            run: ended.id,
            resource: target.id,
            confidence: .corroborated
        )
        let scenarios: [(name: String, graph: ResourceOwnershipGraph)] = [
            (
                "unknown ownership edge",
                ResourceOwnershipGraph(
                    runs: [ended],
                    resources: [.process(target), .worktree(uncertain)],
                    edges: [
                        targetEdge,
                        RuleTestFixtures.edge(
                            run: ended.id,
                            resource: uncertain.id,
                            confidence: .unknown
                        ),
                    ]
                )
            ),
            (
                "heuristic ownership edge",
                ResourceOwnershipGraph(
                    runs: [ended],
                    resources: [.process(target), .worktree(uncertain)],
                    edges: [
                        targetEdge,
                        RuleTestFixtures.edge(
                            run: ended.id,
                            resource: uncertain.id,
                            confidence: .heuristic
                        ),
                    ]
                )
            ),
            (
                "ambiguous shared resource",
                ResourceOwnershipGraph(
                    runs: [ended, other],
                    resources: [.process(target), .process(shared)],
                    edges: [
                        targetEdge,
                        RuleTestFixtures.edge(
                            run: ended.id,
                            resource: shared.id,
                            confidence: .unknown
                        ),
                        RuleTestFixtures.edge(
                            run: other.id,
                            resource: shared.id,
                            confidence: .unknown
                        ),
                    ]
                )
            ),
            (
                "shared port",
                ResourceOwnershipGraph(
                    runs: [ended, other],
                    resources: [.process(target), .port(port)],
                    edges: [
                        targetEdge,
                        RuleTestFixtures.edge(run: ended.id, resource: port.id),
                        RuleTestFixtures.edge(run: other.id, resource: port.id),
                    ]
                )
            ),
            (
                "dirty worktree",
                ResourceOwnershipGraph(
                    runs: [ended],
                    resources: [.process(target), .worktree(dirty)],
                    edges: [
                        targetEdge,
                        RuleTestFixtures.edge(run: ended.id, resource: dirty.id),
                    ]
                )
            ),
        ]

        for scenario in scenarios {
            let result = RuleEngine.default.evaluate(
                graph: scenario.graph,
                previousFindings: [],
                now: RuleTestFixtures.now
            )
            let cleanup = try XCTUnwrap(
                result.findings.first { $0.kind == .orphanProcessTree },
                scenario.name
            )
            XCTAssertEqual(cleanup.actionability, .blocked, scenario.name)
            XCTAssertFalse(
                result.findings.contains {
                    [.orphanProcessTree, .orphanBrowser, .staleAgentService].contains($0.kind)
                        && $0.actionability == .eligible
                },
                scenario.name
            )
        }
    }

    func testActiveRunDowngradesEligibleCleanupWithoutChangingIdentityOrEvidence() throws {
        let process = RuleTestFixtures.process(cpuPercent: 0.75)
        let run = RuleTestFixtures.run(id: "codex:A", lifecycle: .live)
        let graph = ResourceOwnershipGraph(
            runs: [run],
            resources: [.process(process)],
            edges: [RuleTestFixtures.edge(run: run.id, resource: process.id)]
        )
        let evidence = [RuleTestFixtures.evidence(source: "static", key: "cleanup")]
        let original = Finding(
            id: FindingID("finding:static-cleanup"),
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: .eligible,
            runIDs: [run.id],
            resourceIDs: [process.id],
            ruleVersion: "static-cleanup/v1",
            evidence: evidence,
            firstObservedAt: RuleTestFixtures.now,
            lastObservedAt: RuleTestFixtures.now,
            dismissed: false
        )

        let result = RuleEngine(rules: [StaticFindingRule(finding: original)]).evaluate(
            graph: graph,
            previousFindings: [],
            now: RuleTestFixtures.now
        )
        let reconciled = try XCTUnwrap(result.findings.first)

        XCTAssertEqual(result.runStates[run.id], .active)
        XCTAssertEqual(reconciled.actionability, .blocked)
        XCTAssertEqual(reconciled.id, original.id)
        XCTAssertEqual(reconciled.evidence, original.evidence)
    }

    func testDuplicatePreviousFindingIDsMergeDeterministicallyWithoutCrashing() throws {
        let graph = RuleTestFixtures.singleProcessGraph(lifecycle: .ended)
        let current = try XCTUnwrap(
            RuleEngine.default.evaluate(
                graph: graph,
                previousFindings: [],
                now: RuleTestFixtures.now
            ).findings.first
        )
        let earliest = RuleTestFixtures.now.addingTimeInterval(-600)
        let later = RuleTestFixtures.now.addingTimeInterval(-300)
        let dismissed = current.copyForHistory(firstObservedAt: earliest, dismissed: true)
        let active = current.copyForHistory(firstObservedAt: later, dismissed: false)
        let alsoDismissed = current.copyForHistory(firstObservedAt: later, dismissed: true)

        let first = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [dismissed, active],
            now: RuleTestFixtures.now
        )
        let replay = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [active, dismissed],
            now: RuleTestFixtures.now
        )

        XCTAssertEqual(first, replay)
        XCTAssertEqual(first.findings.first?.firstObservedAt, earliest)
        XCTAssertEqual(first.findings.first?.dismissed, false)

        let allDismissed = RuleEngine.default.evaluate(
            graph: graph,
            previousFindings: [alsoDismissed, dismissed],
            now: RuleTestFixtures.now
        )
        XCTAssertEqual(allDismissed.findings.first?.firstObservedAt, earliest)
        XCTAssertEqual(allDismissed.findings.first?.dismissed, true)
    }
}

private struct FixedEvidenceRule: FindingRule {
    let version = "fixed-evidence/v1"
    let key: String

    func evaluate(graph _: ResourceOwnershipGraph, now: Date) -> [Finding] {
        [
            Finding(
                id: FindingID("finding:fixed"),
                kind: .orphanBrowser,
                severity: .warning,
                actionability: .informational,
                runIDs: [],
                resourceIDs: [],
                ruleVersion: version,
                evidence: [
                    EvidenceReference(
                        source: "fixture",
                        key: key,
                        confidence: .verified,
                        observedAt: now
                    )
                ],
                firstObservedAt: now,
                lastObservedAt: now,
                dismissed: false
            )
        ]
    }
}

private struct StaticFindingRule: FindingRule {
    let finding: Finding

    var version: String { finding.ruleVersion }

    func evaluate(graph _: ResourceOwnershipGraph, now _: Date) -> [Finding] {
        [finding]
    }
}

private extension Finding {
    func copyForHistory(firstObservedAt: Date, dismissed: Bool) -> Finding {
        Finding(
            id: id,
            kind: kind,
            severity: severity,
            actionability: actionability,
            runIDs: runIDs,
            resourceIDs: resourceIDs,
            ruleVersion: ruleVersion,
            evidence: evidence,
            firstObservedAt: firstObservedAt,
            lastObservedAt: firstObservedAt,
            dismissed: dismissed
        )
    }
}
