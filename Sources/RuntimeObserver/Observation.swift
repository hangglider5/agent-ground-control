import Foundation
import GroundControlModel

public struct ProcessObservation: Sendable, Equatable {
    public let identity: ProcessIdentity
    public let resourceID: ResourceID
    public let parentPID: Int32
    public let commandName: String
    public let cpuPercent: Double
    public let residentBytes: UInt64
    public let workingDirectory: String?

    public init(
        identity: ProcessIdentity,
        resourceID: ResourceID,
        parentPID: Int32,
        commandName: String,
        cpuPercent: Double,
        residentBytes: UInt64,
        workingDirectory: String?
    ) {
        self.identity = identity
        self.resourceID = resourceID
        self.parentPID = parentPID
        self.commandName = commandName
        self.cpuPercent = cpuPercent
        self.residentBytes = residentBytes
        self.workingDirectory = workingDirectory
    }
}

public struct PortObservation: Sendable, Equatable {
    public let transport: String
    public let localAddress: String
    public let port: UInt16
    public let ownerProcessID: ResourceID

    public init(
        transport: String,
        localAddress: String,
        port: UInt16,
        ownerProcessID: ResourceID
    ) {
        self.transport = transport
        self.localAddress = localAddress
        self.port = port
        self.ownerProcessID = ownerProcessID
    }
}

public struct ServiceObservation: Sendable, Equatable {
    public let label: String
    public let status: String
    public let ownerPID: Int32?

    public init(label: String, status: String, ownerPID: Int32?) {
        self.label = label
        self.status = status
        self.ownerPID = ownerPID
    }
}

public struct WorktreeObservation: Sendable, Equatable {
    public let rootPath: String
    public let isDirty: Bool
    public let sourceProcessIDs: [ResourceID]

    public init(rootPath: String, isDirty: Bool, sourceProcessIDs: [ResourceID]) {
        self.rootPath = rootPath
        self.isDirty = isDirty
        self.sourceProcessIDs = sourceProcessIDs
    }
}

public struct AgentIdentityObservation: Codable, Sendable, Equatable {
    public let agentKind: AgentKind
    public let externalID: String
    public let displayName: String
    public let lifecycle: RunLifecycle
    public let rootProcessIdentity: ProcessIdentity?
    public let workingDirectory: String?
    public let evidence: [EvidenceReference]

    public init(
        agentKind: AgentKind,
        externalID: String,
        displayName: String,
        lifecycle: RunLifecycle,
        rootProcessIdentity: ProcessIdentity?,
        workingDirectory: String?,
        evidence: [EvidenceReference]
    ) {
        self.agentKind = agentKind
        self.externalID = externalID
        self.displayName = displayName
        self.lifecycle = lifecycle
        self.rootProcessIdentity = rootProcessIdentity
        self.workingDirectory = workingDirectory
        self.evidence = evidence
    }
}

public struct ObservationBatch: Sendable, Equatable {
    public let observedAt: Date
    public let processes: [ProcessObservation]
    public let ports: [PortObservation]
    public let services: [ServiceObservation]
    public let worktrees: [WorktreeObservation]
    public let identities: [AgentIdentityObservation]
    public let capabilityErrors: [CapabilityError]

    public init(
        observedAt: Date,
        processes: [ProcessObservation],
        ports: [PortObservation],
        services: [ServiceObservation],
        worktrees: [WorktreeObservation],
        identities: [AgentIdentityObservation],
        capabilityErrors: [CapabilityError]
    ) {
        self.observedAt = observedAt
        self.processes = processes
        self.ports = ports
        self.services = services
        self.worktrees = worktrees
        self.identities = identities
        self.capabilityErrors = capabilityErrors
    }
}

public protocol ProcessObserving: Sendable {
    func scan() async throws -> [ProcessObservation]
}

public protocol PortObserving: Sendable {
    func scan(processes: [ProcessObservation]) async throws -> [PortObservation]
}

public protocol LaunchdObserving: Sendable {
    func scan() async throws -> [ServiceObservation]
}

public protocol WorktreeObserving: Sendable {
    func scan(processes: [ProcessObservation]) async throws -> [WorktreeObservation]
}

public protocol RuntimeScanning: Sendable {
    func scan() async -> ObservationBatch
}
