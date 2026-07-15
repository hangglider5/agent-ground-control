import Foundation

public struct CapabilityError: Codable, Equatable, Sendable {
    public let capability: String
    public let code: String
    public let message: String

    public init(capability: String, code: String, message: String) {
        self.capability = capability
        self.code = code
        self.message = message
    }
}

public struct RuntimeSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: SnapshotID
    public let observedAt: Date
    public let runs: [AgentRun]
    public let resources: [Resource]
    public let edges: [OwnershipEdge]
    public let findings: [Finding]
    public let capabilityErrors: [CapabilityError]

    public init(
        id: SnapshotID,
        observedAt: Date,
        runs: [AgentRun],
        resources: [Resource],
        edges: [OwnershipEdge],
        findings: [Finding],
        capabilityErrors: [CapabilityError]
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.observedAt = observedAt
        self.runs = runs.sorted { $0.id.rawValue < $1.id.rawValue }
        self.resources = resources.sorted { $0.id.rawValue < $1.id.rawValue }
        self.edges = edges.sorted(by: Self.edgeComesBefore)
        self.findings = findings.sorted { $0.id.rawValue < $1.id.rawValue }
        self.capabilityErrors = capabilityErrors.sorted(by: Self.capabilityErrorComesBefore)
    }

    private static func edgeComesBefore(_ lhs: OwnershipEdge, _ rhs: OwnershipEdge) -> Bool {
        (lhs.runID.rawValue, lhs.resourceID.rawValue, lhs.kind)
            < (rhs.runID.rawValue, rhs.resourceID.rawValue, rhs.kind)
    }

    private static func capabilityErrorComesBefore(_ lhs: CapabilityError, _ rhs: CapabilityError) -> Bool {
        (lhs.capability, lhs.code, lhs.message) < (rhs.capability, rhs.code, rhs.message)
    }
}

public extension JSONEncoder {
    static var groundControl: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public extension JSONDecoder {
    static var groundControl: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
