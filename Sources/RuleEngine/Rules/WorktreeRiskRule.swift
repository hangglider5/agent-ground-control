import Foundation
import GroundControlModel

public struct WorktreeRiskRule: FindingRule {
    public let version = "dirty-worktree-risk/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        let backingBrowserProcesses = RuleSupport.backingBrowserProcessIDs(graph)
        return graph.runs.flatMap { run -> [Finding] in
            guard run.lifecycle == .ended else { return [] }
            let runEdges = graph.edges.filter { $0.runID == run.id }
            let cleanupEdges = runEdges.filter { edge in
                guard edge.confidence >= .corroborated else { return false }
                switch resources[edge.resourceID] {
                case .process:
                    return !backingBrowserProcesses.contains(edge.resourceID)
                case .browser:
                    return true
                case .service(let service):
                    return RuleSupport.serviceIsActive(service)
                case .port, .worktree, nil:
                    return false
                }
            }
            guard !cleanupEdges.isEmpty else { return [] }
            return runEdges.compactMap { edge in
                guard case .worktree(let worktree) = resources[edge.resourceID], worktree.isDirty else {
                    return nil
                }
                return RuleSupport.finding(
                    version: version,
                    kind: .dirtyWorktreeRisk,
                    severity: .critical,
                    actionability: .blocked,
                    runIDs: [run.id],
                    resourceIDs: cleanupEdges.map(\.resourceID) + [edge.resourceID],
                    evidence: cleanupEdges.flatMap(\.evidence) + edge.evidence,
                    now: now
                )
            }
        }
    }
}
