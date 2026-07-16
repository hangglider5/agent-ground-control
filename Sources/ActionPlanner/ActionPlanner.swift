import CryptoKit
import Foundation
import GroundControlModel
import SystemSupport

public enum AgentControlAction: String, Codable, CaseIterable, Sendable {
    case gatewayRestart = "gateway_restart"
    case gatewayStop = "gateway_stop"
}

public enum LaunchctlAction: String, Codable, CaseIterable, Sendable {
    case kickstart
    case bootout
}

public protocol ActionPlanning: Sendable {
    func plan(findingID: FindingID, snapshot: RuntimeSnapshot) async -> PlanEnvelope
}

public struct ActionPlanner: ActionPlanning, Sendable {
    private struct PlanIdentityMaterial: Codable {
        let snapshotID: SnapshotID
        let findingID: FindingID
        let affectedRunIDs: [RunID]
        let affectedResourceIDs: [ResourceID]
        let operations: [PlannedOperation]
        let blockers: [PlanBlocker]
        let ruleVersions: [String]
    }

    private struct OperationCandidate {
        let operation: PlannedOperation
        let resourceID: ResourceID
        let processDepth: Int
    }

    private let clock: any Clock
    private let vault: ConfirmationVault
    private let validator: any ActionValidating

    public init() {
        let clock = SystemClock()
        self.clock = clock
        vault = ConfirmationVault(clock: clock)
        validator = ActionValidator()
    }

    init(
        clock: any Clock,
        vault: ConfirmationVault? = nil,
        validator: any ActionValidating = ActionValidator()
    ) {
        self.clock = clock
        self.vault = vault ?? ConfirmationVault(clock: clock)
        self.validator = validator
    }

    public func plan(findingID: FindingID, snapshot: RuntimeSnapshot) async -> PlanEnvelope {
        let createdAt = clock.now
        let expiresAt = createdAt.addingTimeInterval(30)
        guard let finding = snapshot.findings.first(where: { $0.id == findingID }) else {
            return blockedEnvelope(
                findingID: findingID,
                snapshot: snapshot,
                createdAt: createdAt,
                expiresAt: expiresAt,
                affectedRunIDs: [],
                affectedResourceIDs: [],
                operations: [],
                blockers: [
                    PlanBlocker(
                        code: .capabilityUnavailable,
                        message: "The requested Finding is absent from the current snapshot.",
                        evidence: []
                    )
                ],
                ruleVersions: []
            )
        }

        let affectedResourceIDs = Self.affectedResources(for: finding, snapshot: snapshot)
        let affectedRunIDs = Self.affectedRuns(
            for: finding,
            affectedResourceIDs: affectedResourceIDs,
            snapshot: snapshot
        )
        var blockers: [PlanBlocker] = []
        if finding.actionability != .eligible {
            blockers.append(
                PlanBlocker(
                    code: .capabilityUnavailable,
                    message: "Only eligible Findings may produce a confirmation token.",
                    evidence: finding.evidence
                ))
        }
        for resourceID in affectedResourceIDs {
            blockers.append(
                contentsOf: validator.planningBlockers(
                    finding: finding,
                    resourceID: resourceID,
                    against: snapshot,
                    now: createdAt
                ))
        }

        let operations = Self.plannedOperations(
            finding: finding,
            affectedResourceIDs: affectedResourceIDs,
            snapshot: snapshot
        )
        if operations.isEmpty {
            blockers.append(
                PlanBlocker(
                    code: .capabilityUnavailable,
                    message: "No documented graceful operation exists for the affected resources.",
                    evidence: finding.evidence
                ))
        }
        let normalizedBlockers = ActionValidator.normalized(blockers)
        let ruleVersions = relevantRuleVersions(finding: finding, snapshot: snapshot)
        let plan = makePlan(
            snapshotID: snapshot.id,
            findingID: findingID,
            createdAt: createdAt,
            expiresAt: expiresAt,
            operations: operations,
            blockers: normalizedBlockers,
            affectedRunIDs: affectedRunIDs,
            affectedResourceIDs: affectedResourceIDs,
            ruleVersions: ruleVersions
        )
        guard normalizedBlockers.isEmpty else {
            return PlanEnvelope(plan: plan, confirmationToken: nil)
        }
        let token = await vault.issue(planID: plan.id, expiresAt: expiresAt)
        return PlanEnvelope(plan: plan, confirmationToken: token)
    }

    private func blockedEnvelope(
        findingID: FindingID,
        snapshot: RuntimeSnapshot,
        createdAt: Date,
        expiresAt: Date,
        affectedRunIDs: [RunID],
        affectedResourceIDs: [ResourceID],
        operations: [PlannedOperation],
        blockers: [PlanBlocker],
        ruleVersions: [String]
    ) -> PlanEnvelope {
        PlanEnvelope(
            plan: makePlan(
                snapshotID: snapshot.id,
                findingID: findingID,
                createdAt: createdAt,
                expiresAt: expiresAt,
                operations: operations,
                blockers: ActionValidator.normalized(blockers),
                affectedRunIDs: affectedRunIDs,
                affectedResourceIDs: affectedResourceIDs,
                ruleVersions: ruleVersions
            ),
            confirmationToken: nil
        )
    }

    private func makePlan(
        snapshotID: SnapshotID,
        findingID: FindingID,
        createdAt: Date,
        expiresAt: Date,
        operations: [PlannedOperation],
        blockers: [PlanBlocker],
        affectedRunIDs: [RunID],
        affectedResourceIDs: [ResourceID],
        ruleVersions: [String]
    ) -> ActionPlan {
        let material = PlanIdentityMaterial(
            snapshotID: snapshotID,
            findingID: findingID,
            affectedRunIDs: affectedRunIDs.sorted { $0.rawValue < $1.rawValue },
            affectedResourceIDs: affectedResourceIDs.sorted { $0.rawValue < $1.rawValue },
            operations: operations,
            blockers: blockers,
            ruleVersions: ruleVersions.sorted()
        )
        let data = try! JSONEncoder.groundControl.encode(material)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ActionPlan(
            id: ActionPlanID("plan:" + digest),
            snapshotID: snapshotID,
            findingID: findingID,
            createdAt: createdAt,
            expiresAt: expiresAt,
            operations: operations,
            blockers: blockers,
            affectedRunIDs: affectedRunIDs,
            affectedResourceIDs: affectedResourceIDs
        )
    }

    static func affectedResources(
        for finding: Finding,
        snapshot: RuntimeSnapshot
    ) -> [ResourceID] {
        let resources = Dictionary(uniqueKeysWithValues: snapshot.resources.map { ($0.id, $0) })
        var ids = Set(finding.resourceIDs)
        ids.formUnion(snapshot.edges.filter { finding.runIDs.contains($0.runID) }.map(\.resourceID))
        for resourceID in Array(ids) {
            switch resources[resourceID] {
            case .browser(let browser):
                ids.insert(browser.processID)
            case .port(let port):
                ids.insert(port.ownerProcessID)
            case .process, .service, .worktree, nil:
                break
            }
        }
        return ids.sorted { $0.rawValue < $1.rawValue }
    }

    static func affectedRuns(
        for finding: Finding,
        affectedResourceIDs: [ResourceID],
        snapshot: RuntimeSnapshot
    ) -> [RunID] {
        let resources = Set(affectedResourceIDs)
        return Array(
            Set(finding.runIDs).union(
                snapshot.edges.filter { resources.contains($0.resourceID) }.map(\.runID)
            )
        ).sorted { $0.rawValue < $1.rawValue }
    }

    static func plannedOperations(
        finding: Finding,
        affectedResourceIDs: [ResourceID],
        snapshot: RuntimeSnapshot
    ) -> [PlannedOperation] {
        let resources = Dictionary(uniqueKeysWithValues: snapshot.resources.map { ($0.id, $0) })
        let owners = Dictionary(grouping: snapshot.edges, by: \.resourceID)
        let runs = Dictionary(uniqueKeysWithValues: snapshot.runs.map { ($0.id, $0) })
        let processDepths = processDepths(resources: resources)
        var candidates: [OperationCandidate] = []

        for resourceID in finding.resourceIDs.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let resource = resources[resourceID] else { continue }
            let ownerRuns = (owners[resourceID] ?? []).compactMap { runs[$0.runID] }
            switch resource {
            case .process(let process):
                if let control = openClawControl(ownerRuns: ownerRuns, resources: resources) {
                    candidates.append(
                        OperationCandidate(operation: control, resourceID: resourceID, processDepth: 0))
                } else {
                    candidates.append(
                        OperationCandidate(
                            operation: .terminate(identity: process.identity),
                            resourceID: resourceID,
                            processDepth: processDepths[resourceID] ?? 0
                        ))
                }
            case .browser(let browser):
                guard case .process(let process) = resources[browser.processID] else { continue }
                if let control = openClawControl(ownerRuns: ownerRuns, resources: resources) {
                    candidates.append(
                        OperationCandidate(operation: control, resourceID: resourceID, processDepth: 0))
                } else {
                    candidates.append(
                        OperationCandidate(
                            operation: .terminate(identity: process.identity),
                            resourceID: browser.processID,
                            processDepth: processDepths[browser.processID] ?? 0
                        ))
                }
            case .port(let port):
                guard case .process(let process) = resources[port.ownerProcessID] else { continue }
                candidates.append(
                    OperationCandidate(
                        operation: .terminate(identity: process.identity),
                        resourceID: port.ownerProcessID,
                        processDepth: processDepths[port.ownerProcessID] ?? 0
                    ))
            case .service(let service):
                if ownerRuns.contains(where: { $0.agentKind == .openClaw }) {
                    if let control = openClawControl(
                        ownerRuns: ownerRuns,
                        resources: resources,
                        serviceLabel: service.label
                    ) {
                        candidates.append(
                            OperationCandidate(
                                operation: control,
                                resourceID: resourceID,
                                processDepth: 0
                            ))
                    }
                } else {
                    candidates.append(
                        OperationCandidate(
                            operation: .launchctl(
                                label: service.label,
                                action: LaunchctlAction.bootout.rawValue
                            ),
                            resourceID: resourceID,
                            processDepth: 0
                        ))
                }
            case .worktree:
                break
            }
        }

        var seen: Set<String> = []
        return candidates.sorted(by: operationComesBefore).compactMap { candidate in
            let key = operationKey(candidate.operation)
            guard seen.insert(key).inserted else { return nil }
            return candidate.operation
        }
    }

    private static func openClawControl(
        ownerRuns: [AgentRun],
        resources: [ResourceID: Resource],
        serviceLabel: String? = nil
    ) -> PlannedOperation? {
        guard ownerRuns.count == 1,
            let run = ownerRuns.first,
            run.agentKind == .openClaw,
            run.capability == .available
        else { return nil }
        let discoveredExecutables = run.resourceIDs.compactMap { id -> ProcessIdentity? in
            guard case .process(let process) = resources[id],
                URL(fileURLWithPath: process.identity.executablePath).lastPathComponent == "openclaw"
            else { return nil }
            return process.identity
        }
        guard discoveredExecutables.count == 1, let executableIdentity = discoveredExecutables.first
        else { return nil }
        let profile: String?
        if let serviceLabel {
            profile = Self.profile(from: serviceLabel)
            guard serviceLabel == "ai.openclaw.gateway" || profile != nil else { return nil }
        } else if let externalID = run.externalID, ActionValidator.validProfile(externalID) {
            profile = externalID
        } else {
            profile = nil
        }
        return .agentControl(
            agent: .openClaw,
            action: AgentControlAction.gatewayStop.rawValue,
            profile: profile,
            executableIdentity: executableIdentity
        )
    }

    private static func processDepths(resources: [ResourceID: Resource]) -> [ResourceID: Int] {
        let processes = resources.compactMapValues { resource -> ProcessResource? in
            guard case .process(let process) = resource else { return nil }
            return process
        }
        let idByPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.value.identity.pid, $0.key) })
        func depth(of id: ResourceID) -> Int {
            var depth = 0
            var current = id
            var visited: Set<ResourceID> = []
            while visited.insert(current).inserted,
                let process = processes[current],
                let parentID = idByPID[process.parentPID]
            {
                depth += 1
                current = parentID
            }
            return depth
        }
        return Dictionary(uniqueKeysWithValues: processes.keys.map { ($0, depth(of: $0)) })
    }

    private static func operationComesBefore(
        _ lhs: OperationCandidate,
        _ rhs: OperationCandidate
    ) -> Bool {
        let lhsClass = operationClass(lhs.operation)
        let rhsClass = operationClass(rhs.operation)
        if lhsClass != rhsClass { return lhsClass < rhsClass }
        if lhsClass == 2, lhs.processDepth != rhs.processDepth {
            return lhs.processDepth > rhs.processDepth
        }
        return (lhs.resourceID.rawValue, operationKey(lhs.operation))
            < (rhs.resourceID.rawValue, operationKey(rhs.operation))
    }

    private static func operationClass(_ operation: PlannedOperation) -> Int {
        switch operation {
        case .agentControl: 0
        case .launchctl: 1
        case .terminate: 2
        }
    }

    private static func operationKey(_ operation: PlannedOperation) -> String {
        switch operation {
        case .agentControl(let agent, let action, let profile, let executableIdentity):
            "agent|\(agent.rawValue)|\(action)|\(profile ?? "")|\(executableIdentity.stableKey)"
        case .launchctl(let label, let action):
            "launchctl|\(label)|\(action)"
        case .terminate(let identity):
            "terminate|\(identity.stableKey)"
        }
    }

    private func relevantRuleVersions(
        finding: Finding,
        snapshot: RuntimeSnapshot
    ) -> [String] {
        let runIDs = Set(finding.runIDs)
        let resourceIDs = Set(finding.resourceIDs)
        return Array(
            Set(
                snapshot.findings.filter { candidate in
                    !runIDs.isDisjoint(with: candidate.runIDs)
                        || !resourceIDs.isDisjoint(with: candidate.resourceIDs)
                }.map(\.ruleVersion)
            )
        ).sorted()
    }

    private static func profile(from label: String) -> String? {
        let prefix = "ai.openclaw."
        guard label.hasPrefix(prefix), label != "ai.openclaw.gateway" else { return nil }
        let profile = String(label.dropFirst(prefix.count))
        return ActionValidator.validProfile(profile) ? profile : nil
    }
}
