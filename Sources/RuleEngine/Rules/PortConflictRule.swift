import Foundation
import GroundControlModel

public struct PortConflictRule: FindingRule {
    public let version = "port-conflict/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        let grouped = Dictionary(grouping: graph.edges, by: \.resourceID)
        return grouped.compactMap { resourceID, edges in
            guard case .port = resources[resourceID] else { return nil }
            let runIDs = Array(Set(edges.map(\.runID)))
            guard runIDs.count > 1 else { return nil }
            return RuleSupport.finding(
                version: version,
                kind: .portOwnershipConflict,
                severity: .critical,
                actionability: .blocked,
                runIDs: runIDs,
                resourceIDs: [resourceID],
                evidence: edges.flatMap(\.evidence),
                now: now
            )
        }
    }
}
