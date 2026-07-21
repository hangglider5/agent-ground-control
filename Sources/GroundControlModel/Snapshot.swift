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

public struct AdapterSnapshotMetadata: Codable, Equatable, Sendable {
    public let kind: AgentKind
    public let capability: AdapterCapability
    public let detectedVersion: String?

    public init(
        kind: AgentKind,
        capability: AdapterCapability,
        detectedVersion: String?
    ) {
        self.kind = kind
        self.capability = capability
        self.detectedVersion = detectedVersion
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
    public let adapterMetadata: [AdapterSnapshotMetadata]

    public init(
        id: SnapshotID,
        observedAt: Date,
        runs: [AgentRun],
        resources: [Resource],
        edges: [OwnershipEdge],
        findings: [Finding],
        capabilityErrors: [CapabilityError],
        adapterMetadata: [AdapterSnapshotMetadata] = []
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.observedAt = observedAt
        self.runs = runs.sorted { $0.id.rawValue < $1.id.rawValue }
        self.resources = resources.sorted { $0.id.rawValue < $1.id.rawValue }
        self.edges = edges.sorted(by: Self.edgeComesBefore)
        self.findings = findings.sorted { $0.id.rawValue < $1.id.rawValue }
        self.capabilityErrors = capabilityErrors.sorted(by: Self.capabilityErrorComesBefore)
        self.adapterMetadata = Self.normalizedAdapterMetadata(adapterMetadata)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, observedAt, runs, resources, edges, findings, capabilityErrors
        case adapterMetadata
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        id = try container.decode(SnapshotID.self, forKey: .id)
        observedAt = try container.decode(Date.self, forKey: .observedAt)
        runs = try container.decode([AgentRun].self, forKey: .runs)
            .sorted { $0.id.rawValue < $1.id.rawValue }
        resources = try container.decode([Resource].self, forKey: .resources)
            .sorted { $0.id.rawValue < $1.id.rawValue }
        edges = try container.decode([OwnershipEdge].self, forKey: .edges)
            .sorted(by: Self.edgeComesBefore)
        findings = try container.decode([Finding].self, forKey: .findings)
            .sorted { $0.id.rawValue < $1.id.rawValue }
        capabilityErrors = try container.decode([CapabilityError].self, forKey: .capabilityErrors)
            .sorted(by: Self.capabilityErrorComesBefore)
        let decodedAdapterMetadata =
            try container.decodeIfPresent(
                [AdapterSnapshotMetadata].self,
                forKey: .adapterMetadata
            ) ?? []
        guard Set(decodedAdapterMetadata.map(\.kind)).count == decodedAdapterMetadata.count else {
            throw DecodingError.dataCorruptedError(
                forKey: .adapterMetadata,
                in: container,
                debugDescription: "Duplicate adapter metadata kind"
            )
        }
        adapterMetadata = decodedAdapterMetadata.sorted(by: Self.adapterMetadataComesBefore)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(observedAt, forKey: .observedAt)
        try container.encode(runs, forKey: .runs)
        try container.encode(resources, forKey: .resources)
        try container.encode(edges, forKey: .edges)
        try container.encode(findings, forKey: .findings)
        try container.encode(capabilityErrors, forKey: .capabilityErrors)
        try container.encode(adapterMetadata, forKey: .adapterMetadata)
    }

    private static func edgeComesBefore(_ lhs: OwnershipEdge, _ rhs: OwnershipEdge) -> Bool {
        (lhs.runID.rawValue, lhs.resourceID.rawValue, lhs.kind)
            < (rhs.runID.rawValue, rhs.resourceID.rawValue, rhs.kind)
    }

    private static func capabilityErrorComesBefore(_ lhs: CapabilityError, _ rhs: CapabilityError) -> Bool {
        (lhs.capability, lhs.code, lhs.message) < (rhs.capability, rhs.code, rhs.message)
    }

    private static func adapterMetadataComesBefore(
        _ lhs: AdapterSnapshotMetadata,
        _ rhs: AdapterSnapshotMetadata
    ) -> Bool {
        adapterMetadataSortKey(lhs) < adapterMetadataSortKey(rhs)
    }

    private static func normalizedAdapterMetadata(
        _ values: [AdapterSnapshotMetadata]
    ) -> [AdapterSnapshotMetadata] {
        Dictionary(grouping: values, by: \.kind).map { kind, candidates in
            guard candidates.count > 1 else { return candidates[0] }
            let versions = Set(candidates.map(\.detectedVersion))
            return AdapterSnapshotMetadata(
                kind: kind,
                capability: .degraded(reason: "adapter_metadata_conflict"),
                detectedVersion: versions.count == 1 ? candidates[0].detectedVersion : nil
            )
        }.sorted(by: adapterMetadataComesBefore)
    }

    private static func adapterMetadataSortKey(
        _ value: AdapterSnapshotMetadata
    ) -> (String, String, String) {
        let capability: String
        switch value.capability {
        case .available: capability = "0"
        case .degraded(let reason): capability = "1:\(reason)"
        case .unavailable(let reason): capability = "2:\(reason)"
        }
        return (value.kind.rawValue, capability, value.detectedVersion ?? "")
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
