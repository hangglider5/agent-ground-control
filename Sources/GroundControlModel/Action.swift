import Foundation

public enum PlanBlockerCode: String, Codable, Sendable {
    case activeRun = "active_run"
    case unknownRun = "unknown_run"
    case ambiguousOwnership = "ambiguous_ownership"
    case sharedResource = "shared_resource"
    case dirtyWorktree = "dirty_worktree"
    case staleSnapshot = "stale_snapshot"
    case processIdentityChanged = "process_identity_changed"
    case capabilityUnavailable = "capability_unavailable"
    case tokenExpired = "token_expired"
}

public enum PlannedOperation: Codable, Equatable, Sendable {
    case agentControl(
        agent: AgentKind,
        action: String,
        profile: String?,
        executableIdentity: ProcessIdentity
    )
    case launchctl(label: String, action: String)
    case terminate(identity: ProcessIdentity)
}

public enum ActionOutcome: String, Codable, Sendable {
    case blocked, succeeded, failed, partiallySucceeded
}

public struct PlanBlocker: Codable, Equatable, Sendable {
    public let code: PlanBlockerCode
    public let message: String
    public let evidence: [EvidenceReference]

    public init(code: PlanBlockerCode, message: String, evidence: [EvidenceReference]) {
        self.code = code
        self.message = message
        self.evidence = evidence
    }
}

public enum OperationResultStatus: String, Codable, Equatable, Sendable {
    case completed
    case failed
    case skipped
}

public struct OperationResult: Codable, Equatable, Sendable {
    public let operation: PlannedOperation
    public let status: OperationResultStatus
    public let errorCode: String?

    public var succeeded: Bool { status == .completed }

    public init(operation: PlannedOperation, succeeded: Bool, errorCode: String?) {
        self.operation = operation
        status = succeeded ? .completed : .failed
        self.errorCode = errorCode
    }

    public init(
        operation: PlannedOperation,
        status: OperationResultStatus,
        errorCode: String?
    ) {
        self.operation = operation
        self.status = status
        self.errorCode = errorCode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        operation = try container.decode(PlannedOperation.self, forKey: .operation)
        errorCode = try container.decodeIfPresent(String.self, forKey: .errorCode)
        let decodedStatus = try container.decodeIfPresent(
            OperationResultStatus.self,
            forKey: .status
        )
        let legacySucceeded = try container.decodeIfPresent(Bool.self, forKey: .succeeded)

        switch (decodedStatus, legacySucceeded) {
        case (.some(let status), .some(let succeeded)):
            guard (status == .completed) == succeeded else {
                throw DecodingError.dataCorruptedError(
                    forKey: .succeeded,
                    in: container,
                    debugDescription: "Operation status contradicts succeeded"
                )
            }
            self.status = status
        case (.some(let status), .none):
            self.status = status
        case (.none, .some(let succeeded)):
            status = succeeded ? .completed : .failed
        case (.none, .none):
            throw DecodingError.keyNotFound(
                CodingKeys.status,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Operation result requires status or succeeded"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(operation, forKey: .operation)
        try container.encode(status, forKey: .status)
        try container.encode(succeeded, forKey: .succeeded)
        try container.encodeIfPresent(errorCode, forKey: .errorCode)
    }

    private enum CodingKeys: String, CodingKey {
        case operation
        case status
        case succeeded
        case errorCode
    }
}

public struct ActionPlan: Codable, Equatable, Sendable, Identifiable {
    public let id: ActionPlanID
    public let snapshotID: SnapshotID
    public let findingID: FindingID
    public let createdAt: Date
    public let expiresAt: Date
    public let operations: [PlannedOperation]
    public let blockers: [PlanBlocker]
    public let affectedRunIDs: [RunID]
    public let affectedResourceIDs: [ResourceID]

    public init(
        id: ActionPlanID,
        snapshotID: SnapshotID,
        findingID: FindingID,
        createdAt: Date,
        expiresAt: Date,
        operations: [PlannedOperation],
        blockers: [PlanBlocker],
        affectedRunIDs: [RunID],
        affectedResourceIDs: [ResourceID]
    ) {
        self.id = id
        self.snapshotID = snapshotID
        self.findingID = findingID
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.operations = operations
        self.blockers = blockers
        self.affectedRunIDs = affectedRunIDs.sorted { $0.rawValue < $1.rawValue }
        self.affectedResourceIDs = affectedResourceIDs.sorted { $0.rawValue < $1.rawValue }
    }
}

public struct PlanEnvelope: Codable, Equatable, Sendable {
    public let plan: ActionPlan
    public let confirmationToken: String?

    public init(plan: ActionPlan, confirmationToken: String?) {
        self.plan = plan
        self.confirmationToken = confirmationToken
    }
}

public struct ActionReceipt: Codable, Equatable, Sendable, Identifiable {
    public let id: ActionReceiptID
    public let planID: ActionPlanID
    public let findingID: FindingID
    public let createdAt: Date
    public let outcome: ActionOutcome
    public let preconditionResults: [PlanBlocker]
    public let operationResults: [OperationResult]
    public let postActionSnapshotID: SnapshotID?

    public init(
        id: ActionReceiptID,
        planID: ActionPlanID,
        findingID: FindingID,
        createdAt: Date,
        outcome: ActionOutcome,
        preconditionResults: [PlanBlocker],
        operationResults: [OperationResult],
        postActionSnapshotID: SnapshotID?
    ) {
        self.id = id
        self.planID = planID
        self.findingID = findingID
        self.createdAt = createdAt
        self.outcome = outcome
        self.preconditionResults = preconditionResults
        self.operationResults = operationResults
        self.postActionSnapshotID = postActionSnapshotID
    }
}
