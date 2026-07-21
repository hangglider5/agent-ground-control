import Foundation

public enum AgentKind: String, Codable, CaseIterable, Sendable {
    case codex, openClaw, hermes, generic, demo
}

public enum RunState: String, Codable, CaseIterable, Sendable {
    case active, idle, unhealthy, orphaned, unknown
}

public enum RunLifecycle: String, Codable, Sendable {
    case live, ended, unavailable
}

public enum ConfidenceTier: Int, Codable, Comparable, Sendable {
    case unknown = 0, heuristic = 1, corroborated = 2, verified = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum AdapterCapability: Codable, Equatable, Sendable {
    case available
    case degraded(reason: String)
    case unavailable(reason: String)
}

public struct AgentRun: Codable, Equatable, Sendable, Identifiable {
    public let id: RunID
    public let agentKind: AgentKind
    public let externalID: String?
    public let displayName: String
    public let lifecycle: RunLifecycle
    public var state: RunState
    public let startedAt: Date?
    public let lastObservedAt: Date
    public let workingDirectory: String?
    public let resourceIDs: [ResourceID]
    public let findingIDs: [FindingID]
    public let capability: AdapterCapability

    public init(
        id: RunID,
        agentKind: AgentKind,
        externalID: String?,
        displayName: String,
        lifecycle: RunLifecycle,
        state: RunState,
        startedAt: Date?,
        lastObservedAt: Date,
        workingDirectory: String?,
        resourceIDs: [ResourceID],
        findingIDs: [FindingID],
        capability: AdapterCapability
    ) {
        self.id = id
        self.agentKind = agentKind
        self.externalID = externalID
        self.displayName = displayName
        self.lifecycle = lifecycle
        self.state = state
        self.startedAt = startedAt
        self.lastObservedAt = lastObservedAt
        self.workingDirectory = workingDirectory
        self.resourceIDs = resourceIDs.sorted { $0.rawValue < $1.rawValue }
        self.findingIDs = findingIDs.sorted { $0.rawValue < $1.rawValue }
        self.capability = capability
    }
}
