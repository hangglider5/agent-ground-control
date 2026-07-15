import Foundation

public struct EvidenceReference: Codable, Equatable, Sendable {
    public let source: String
    public let key: String
    public let confidence: ConfidenceTier
    public let observedAt: Date

    public init(source: String, key: String, confidence: ConfidenceTier, observedAt: Date) {
        self.source = source
        self.key = key
        self.confidence = confidence
        self.observedAt = observedAt
    }
}

public struct OwnershipEdge: Codable, Equatable, Sendable {
    public let runID: RunID
    public let resourceID: ResourceID
    public let kind: String
    public let confidence: ConfidenceTier
    public let evidence: [EvidenceReference]

    public init(
        runID: RunID,
        resourceID: ResourceID,
        kind: String,
        confidence: ConfidenceTier,
        evidence: [EvidenceReference]
    ) {
        self.runID = runID
        self.resourceID = resourceID
        self.kind = kind
        self.confidence = confidence
        self.evidence = evidence
    }
}

public struct ResourceOwnershipGraph: Codable, Equatable, Sendable {
    public let runs: [AgentRun]
    public let resources: [Resource]
    public let edges: [OwnershipEdge]

    public init(runs: [AgentRun], resources: [Resource], edges: [OwnershipEdge]) {
        self.runs = runs.sorted { $0.id.rawValue < $1.id.rawValue }
        self.resources = resources.sorted { $0.id.rawValue < $1.id.rawValue }
        self.edges = edges.sorted(by: Self.edgeComesBefore)
    }

    private static func edgeComesBefore(_ lhs: OwnershipEdge, _ rhs: OwnershipEdge) -> Bool {
        (lhs.runID.rawValue, lhs.resourceID.rawValue, lhs.kind)
            < (rhs.runID.rawValue, rhs.resourceID.rawValue, rhs.kind)
    }
}
