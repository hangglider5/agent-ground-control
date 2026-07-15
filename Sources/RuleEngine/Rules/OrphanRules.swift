import Foundation
import GroundControlModel

public struct OrphanProcessRule: FindingRule {
    public let version = "orphan-process/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        let backingBrowserProcesses = RuleSupport.backingBrowserProcessIDs(graph)
        return graph.runs.compactMap { run in
            guard run.lifecycle == .ended else { return nil }
            let edges = graph.edges.filter { edge in
                guard edge.runID == run.id,
                    edge.confidence >= .corroborated,
                    !backingBrowserProcesses.contains(edge.resourceID),
                    case .process = resources[edge.resourceID]
                else { return false }
                return true
            }
            guard !edges.isEmpty else { return nil }
            return RuleSupport.finding(
                version: version,
                kind: .orphanProcessTree,
                severity: .warning,
                actionability: .eligible,
                runIDs: [run.id],
                resourceIDs: edges.map(\.resourceID),
                evidence: edges.flatMap(\.evidence),
                now: now
            )
        }
    }
}

public struct OrphanBrowserRule: FindingRule {
    public let version = "orphan-browser/v1"

    public init() {}

    public func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding] {
        let resources = RuleSupport.resourcesByID(graph)
        return graph.runs.compactMap { run in
            guard run.lifecycle == .ended else { return nil }
            let edges = graph.edges.filter { edge in
                guard edge.runID == run.id,
                    edge.confidence >= .corroborated,
                    case .browser = resources[edge.resourceID]
                else { return false }
                return true
            }
            guard !edges.isEmpty else { return nil }
            return RuleSupport.finding(
                version: version,
                kind: .orphanBrowser,
                severity: .warning,
                actionability: .eligible,
                runIDs: [run.id],
                resourceIDs: edges.map(\.resourceID),
                evidence: edges.flatMap(\.evidence),
                now: now
            )
        }
    }
}
