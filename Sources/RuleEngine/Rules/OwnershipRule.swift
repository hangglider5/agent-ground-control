import Foundation
import GroundControlModel

public struct OwnershipRule: FindingRule {
    public let version = "ownership-ambiguous/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        let grouped = Dictionary(grouping: graph.edges, by: \.resourceID)
        return grouped.compactMap { resourceID, edges in
            if case .port = resources[resourceID] { return nil }
            let runIDs = Array(Set(edges.map(\.runID)))
            guard runIDs.count > 1 || edges.contains(where: { $0.confidence == .unknown }) else {
                return nil
            }
            return RuleSupport.finding(
                version: version,
                kind: .ownershipAmbiguous,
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
