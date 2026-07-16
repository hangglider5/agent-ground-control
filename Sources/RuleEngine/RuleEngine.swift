import CryptoKit
import Foundation
import GroundControlModel
import OwnershipGraph

public protocol FindingRule: Sendable {
    var version: String { get }
    func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding]
}

public struct RuleEvaluation: Sendable, Equatable {
    public let runStates: [RunID: RunState]
    public let findings: [Finding]

    public init(runStates: [RunID: RunState], findings: [Finding]) {
        self.runStates = runStates
        self.findings = findings.sorted { $0.id.rawValue < $1.id.rawValue }
    }
}

public protocol RuleEvaluating: Sendable {
    func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings: [Finding],
        now: Date
    ) -> RuleEvaluation
}

public struct RuleEngine: RuleEvaluating, Sendable {
    private struct PreviousFindingState {
        let firstObservedAt: Date
        let dismissed: Bool
        let materialEvidence: Set<[EvidenceMaterial]>
    }

    private struct EvidenceMaterial: Hashable {
        let source: String
        let key: String
        let confidence: ConfidenceTier
    }

    public static let `default` = RuleEngine(rules: [
        OrphanProcessRule(),
        OrphanBrowserRule(),
        PortConflictRule(),
        ServiceRule(),
        OwnershipRule(),
        WorktreeRiskRule(),
    ])

    private let rules: [any FindingRule]

    public init(rules: [any FindingRule]) {
        self.rules = rules
    }

    public func evaluate(
        graph: ResourceOwnershipGraph,
        previousFindings: [Finding],
        now: Date
    ) -> RuleEvaluation {
        let previousByID = Dictionary(grouping: previousFindings, by: \.id).mapValues {
            PreviousFindingState(
                firstObservedAt: $0.map(\.firstObservedAt).min() ?? now,
                dismissed: $0.allSatisfy(\.dismissed),
                materialEvidence: Set($0.map { Self.materialEvidence($0.evidence) })
            )
        }
        let current = rules.flatMap { $0.evaluate(graph: graph, now: now) }
        let persisted = current.map { finding in
            guard let previous = previousByID[finding.id] else { return finding }
            return Finding(
                id: finding.id,
                kind: finding.kind,
                severity: finding.severity,
                actionability: finding.actionability,
                runIDs: finding.runIDs,
                resourceIDs: finding.resourceIDs,
                ruleVersion: finding.ruleVersion,
                evidence: finding.evidence,
                firstObservedAt: previous.firstObservedAt,
                lastObservedAt: now,
                dismissed: previous.dismissed
                    && previous.materialEvidence == [Self.materialEvidence(finding.evidence)]
            )
        }
        let runStates = resolveRunStates(graph: graph)
        let findings = reconcileCleanupActionability(
            graph: graph,
            runStates: runStates,
            findings: persisted
        )
        return RuleEvaluation(
            runStates: runStates,
            findings: findings
        )
    }

    private static func materialEvidence(_ evidence: [EvidenceReference]) -> [EvidenceMaterial] {
        Array(
            Set(
                evidence.map {
                    EvidenceMaterial(
                        source: $0.source,
                        key: $0.key,
                        confidence: $0.confidence
                    )
                })
        ).sorted {
            ($0.source, $0.key, $0.confidence.rawValue)
                < ($1.source, $1.key, $1.confidence.rawValue)
        }
    }

    private func reconcileCleanupActionability(
        graph: ResourceOwnershipGraph,
        runStates: [RunID: RunState],
        findings: [Finding]
    ) -> [Finding] {
        let blockers = findings.filter {
            $0.kind == .ownershipAmbiguous
                || $0.kind == .portOwnershipConflict
                || $0.kind == .dirtyWorktreeRisk
        }
        return findings.map { finding in
            guard finding.actionability == .eligible else { return finding }

            let runIDs = Set(finding.runIDs)
            let resourceIDs = Set(finding.resourceIDs)
            let affectedEdges = graph.edges.filter {
                runIDs.contains($0.runID) || resourceIDs.contains($0.resourceID)
            }
            let hasUnsafeState = finding.runIDs.contains {
                runStates[$0] != .orphaned
            }
            let hasWeakOwnership = affectedEdges.contains {
                $0.confidence == .unknown || $0.confidence == .heuristic
            }
            let hasOverlappingBlocker = blockers.contains { blocker in
                !runIDs.isDisjoint(with: blocker.runIDs)
                    || !resourceIDs.isDisjoint(with: blocker.resourceIDs)
            }
            guard hasUnsafeState || hasWeakOwnership || hasOverlappingBlocker else {
                return finding
            }
            return Finding(
                id: finding.id,
                kind: finding.kind,
                severity: finding.severity,
                actionability: .blocked,
                runIDs: finding.runIDs,
                resourceIDs: finding.resourceIDs,
                ruleVersion: finding.ruleVersion,
                evidence: finding.evidence,
                firstObservedAt: finding.firstObservedAt,
                lastObservedAt: finding.lastObservedAt,
                dismissed: finding.dismissed
            )
        }
    }

    private func resolveRunStates(graph: ResourceOwnershipGraph) -> [RunID: RunState] {
        let resources = RuleSupport.resourcesByID(graph)
        let edgesByRun = Dictionary(grouping: graph.edges, by: \.runID)
        let conflictedRuns = RuleSupport.portConflictRunIDs(graph)
        return Dictionary(
            uniqueKeysWithValues: graph.runs.map { run in
                let edges = edgesByRun[run.id] ?? []
                let state: RunState
                if run.lifecycle == .unavailable || edges.contains(where: { $0.confidence == .unknown }) {
                    state = .unknown
                } else if run.lifecycle == .live,
                    conflictedRuns.contains(run.id) || hasFailedService(edges: edges, resources: resources)
                {
                    state = .unhealthy
                } else if run.lifecycle == .ended {
                    state = edges.contains(where: { $0.confidence >= .corroborated }) ? .orphaned : .unknown
                } else if hasCurrentActivity(edges: edges, resources: resources) {
                    state = .active
                } else {
                    state = .idle
                }
                return (run.id, state)
            })
    }

    private func hasFailedService(
        edges: [OwnershipEdge],
        resources: [ResourceID: Resource]
    ) -> Bool {
        edges.contains { edge in
            guard case .service(let service) = resources[edge.resourceID] else { return false }
            return !RuleSupport.serviceIsActive(service)
        }
    }

    private func hasCurrentActivity(
        edges: [OwnershipEdge],
        resources: [ResourceID: Resource]
    ) -> Bool {
        edges.contains { edge in
            switch resources[edge.resourceID] {
            case .process(let process):
                process.cpuPercent > 0.5
            case .port:
                true
            case .service(let service):
                RuleSupport.serviceIsActive(service)
            case .browser, .worktree, nil:
                false
            }
        }
    }
}

enum RuleSupport {
    static func finding(
        version: String,
        kind: FindingKind,
        severity: FindingSeverity,
        actionability: FindingActionability,
        runIDs: [RunID],
        resourceIDs: [ResourceID],
        evidence: [EvidenceReference],
        now: Date
    ) -> Finding {
        let sortedRunIDs = Array(Set(runIDs)).sorted { $0.rawValue < $1.rawValue }
        let sortedResourceIDs = Array(Set(resourceIDs)).sorted { $0.rawValue < $1.rawValue }
        let value = "\(version)|\(kind.rawValue)|\(sortedRunIDs)|\(sortedResourceIDs)"
        let digest = SHA256.hash(data: Data(value.utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        let normalizedEvidence =
            evidence.isEmpty
            ? [
                EvidenceReference(
                    source: "rule_engine",
                    key: version,
                    confidence: .unknown,
                    observedAt: now
                )
            ] : mergedEvidence(evidence)
        return Finding(
            id: FindingID("finding:" + digest),
            kind: kind,
            severity: severity,
            actionability: actionability,
            runIDs: sortedRunIDs,
            resourceIDs: sortedResourceIDs,
            ruleVersion: version,
            evidence: normalizedEvidence,
            firstObservedAt: now,
            lastObservedAt: now,
            dismissed: false
        )
    }

    static func resourcesByID(_ graph: ResourceOwnershipGraph) -> [ResourceID: Resource] {
        Dictionary(uniqueKeysWithValues: graph.resources.map { ($0.id, $0) })
    }

    static func runsByID(_ graph: ResourceOwnershipGraph) -> [RunID: AgentRun] {
        Dictionary(uniqueKeysWithValues: graph.runs.map { ($0.id, $0) })
    }

    static func portConflictRunIDs(_ graph: ResourceOwnershipGraph) -> Set<RunID> {
        let resources = resourcesByID(graph)
        let edgesByResource = Dictionary(grouping: graph.edges, by: \.resourceID)
        return Set(
            edgesByResource.flatMap { resourceID, edges -> [RunID] in
                guard case .port = resources[resourceID] else { return [] }
                let runIDs = Array(Set(edges.map(\.runID)))
                return runIDs.count > 1 ? runIDs : []
            })
    }

    static func serviceIsActive(_ service: ServiceResource) -> Bool {
        ["active", "running"].contains(service.status.lowercased())
    }

    static func backingBrowserProcessIDs(_ graph: ResourceOwnershipGraph) -> Set<ResourceID> {
        Set(
            graph.resources.compactMap { resource in
                guard case .browser(let browser) = resource else { return nil }
                return browser.processID
            })
    }

    static func mergedEvidence(_ evidence: [EvidenceReference]) -> [EvidenceReference] {
        var byKey: [String: EvidenceReference] = [:]
        for item in evidence {
            let key = "\(item.source)\u{0}\(item.key)"
            guard let existing = byKey[key] else {
                byKey[key] = item
                continue
            }
            if item.confidence > existing.confidence
                || (item.confidence == existing.confidence
                    && item.observedAt > existing.observedAt)
            {
                byKey[key] = item
            }
        }
        return byKey.values.sorted {
            ($0.source, $0.key, $0.observedAt, $0.confidence.rawValue)
                < ($1.source, $1.key, $1.observedAt, $1.confidence.rawValue)
        }
    }
}
