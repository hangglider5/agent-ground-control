import Foundation
import GroundControlModel

public struct ServiceRule: FindingRule {
    public let version = "stale-service/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        let runs = RuleSupport.runsByID(graph)
        let serviceEdges = graph.edges.filter { edge in
            if case .service = resources[edge.resourceID] { return true }
            return false
        }
        let grouped = Dictionary(grouping: serviceEdges, by: \.resourceID)
        return grouped.compactMap { resourceID, edges in
            guard case .service(let service) = resources[resourceID] else { return nil }
            let staleEdges = edges.filter { edge in
                guard let run = runs[edge.runID] else { return false }
                return (run.lifecycle == .live && !RuleSupport.serviceIsActive(service))
                    || (run.lifecycle == .ended && RuleSupport.serviceIsActive(service))
            }
            guard !staleEdges.isEmpty else { return nil }
            let eligible =
                staleEdges.count == 1
                && runs[staleEdges[0].runID]?.lifecycle == .ended
                && staleEdges[0].confidence >= .corroborated
            return RuleSupport.finding(
                version: version,
                kind: .staleAgentService,
                severity: .warning,
                actionability: eligible ? .eligible : .blocked,
                runIDs: staleEdges.map(\.runID),
                resourceIDs: [resourceID],
                evidence: staleEdges.flatMap(\.evidence),
                now: now
            )
        }
    }
}
