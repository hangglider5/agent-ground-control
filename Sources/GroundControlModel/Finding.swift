import Foundation

public enum FindingSeverity: String, Codable, Sendable {
    case info, warning, critical
}

public enum FindingActionability: String, Codable, Sendable {
    case eligible, blocked, informational
}

public enum FindingKind: String, Codable, Sendable {
    case orphanProcessTree = "orphan_process_tree"
    case orphanBrowser = "orphan_browser"
    case portOwnershipConflict = "port_ownership_conflict"
    case staleAgentService = "stale_agent_service"
    case ownershipAmbiguous = "ownership_ambiguous"
    case dirtyWorktreeRisk = "dirty_worktree_risk"
}

public struct Finding: Codable, Equatable, Sendable, Identifiable {
    public let id: FindingID
    public let kind: FindingKind
    public let severity: FindingSeverity
    public let actionability: FindingActionability
    public let runIDs: [RunID]
    public let resourceIDs: [ResourceID]
    public let ruleVersion: String
    public let evidence: [EvidenceReference]
    public let firstObservedAt: Date
    public let lastObservedAt: Date
    public var dismissed: Bool

    public init(
        id: FindingID,
        kind: FindingKind,
        severity: FindingSeverity,
        actionability: FindingActionability,
        runIDs: [RunID],
        resourceIDs: [ResourceID],
        ruleVersion: String,
        evidence: [EvidenceReference],
        firstObservedAt: Date,
        lastObservedAt: Date,
        dismissed: Bool
    ) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.actionability = actionability
        self.runIDs = runIDs.sorted { $0.rawValue < $1.rawValue }
        self.resourceIDs = resourceIDs.sorted { $0.rawValue < $1.rawValue }
        self.ruleVersion = ruleVersion
        self.evidence = evidence
        self.firstObservedAt = firstObservedAt
        self.lastObservedAt = lastObservedAt
        self.dismissed = dismissed
    }
}
