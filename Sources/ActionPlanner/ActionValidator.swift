import Darwin
import Foundation
import GroundControlModel
import OwnershipGraph

public protocol ActionValidating: Sendable {
    func planningBlockers(
        finding: Finding,
        resourceID: ResourceID,
        against snapshot: RuntimeSnapshot,
        now: Date
    ) -> [PlanBlocker]

    func revalidate(
        plan: ActionPlan,
        against snapshot: RuntimeSnapshot,
        now: Date
    ) -> [PlanBlocker]
}

public struct ActionValidator: ActionValidating, Sendable {
    private static let maximumSnapshotAge: TimeInterval = 5
    private let currentUID: UInt32

    public init() {
        currentUID = getuid()
    }

    init(currentUID: UInt32) {
        self.currentUID = currentUID
    }

    public func planningBlockers(
        finding: Finding,
        resourceID: ResourceID,
        against snapshot: RuntimeSnapshot,
        now: Date
    ) -> [PlanBlocker] {
        let resources = resourcesByID(snapshot)
        let relevantRunIDs = Set(finding.runIDs).union(ownerRunIDs(for: resourceID, in: snapshot))
        var blockers: [PlanBlocker] = []

        if isStale(snapshot, now: now) {
            blockers.append(blocker(.staleSnapshot, "Runtime snapshot is older than five seconds."))
        }
        blockers.append(contentsOf: runStateBlockers(runIDs: relevantRunIDs, snapshot: snapshot))

        let relevantEdges = snapshot.edges.filter {
            relevantRunIDs.contains($0.runID) || $0.resourceID == resourceID
        }
        if relevantEdges.contains(where: { $0.confidence <= .heuristic }) {
            blockers.append(
                blocker(
                    .ambiguousOwnership,
                    "Ownership is heuristic or unknown.",
                    evidence: relevantEdges.flatMap(\.evidence)
                ))
        }
        if hasSharedOwnership(resourceID: resourceID, snapshot: snapshot) {
            blockers.append(
                blocker(.sharedResource, "The resource is claimed by more than one Run."))
        }
        if hasDirtyWorktree(runIDs: relevantRunIDs, resourceID: resourceID, snapshot: snapshot) {
            blockers.append(blocker(.dirtyWorktree, "An affected worktree has uncommitted changes."))
        }
        if resourceIdentityChanged(
            resourceID: resourceID,
            resource: resources[resourceID],
            snapshot: snapshot
        ) {
            blockers.append(
                blocker(.processIdentityChanged, "The planned resource identity is missing or inconsistent."))
        }
        if hasUnavailableCapability(runIDs: relevantRunIDs, snapshot: snapshot) {
            blockers.append(
                blocker(.capabilityUnavailable, "A required Agent capability is unavailable or degraded."))
        }
        return Self.normalized(blockers)
    }

    public func revalidate(
        plan: ActionPlan,
        against snapshot: RuntimeSnapshot,
        now: Date
    ) -> [PlanBlocker] {
        let resources = resourcesByID(snapshot)
        let affectedIDs = Set(plan.affectedResourceIDs)
        let currentFinding = snapshot.findings.first { $0.id == plan.findingID }
        let currentAffectedIDs =
            currentFinding.map {
                Set(ActionPlanner.affectedResources(for: $0, snapshot: snapshot))
            } ?? []
        let currentAffectedRunIDs =
            currentFinding.map {
                Set(
                    ActionPlanner.affectedRuns(
                        for: $0,
                        affectedResourceIDs: Array(currentAffectedIDs),
                        snapshot: snapshot
                    ))
            } ?? []
        let safetyResourceIDs = affectedIDs.union(currentAffectedIDs)
        let runIDs = Set(plan.affectedRunIDs).union(currentAffectedRunIDs)
        var blockers: [PlanBlocker] = []

        if isStale(snapshot, now: now) {
            blockers.append(blocker(.staleSnapshot, "Runtime snapshot is older than five seconds."))
        }
        if now >= plan.expiresAt {
            blockers.append(blocker(.tokenExpired, "The action plan confirmation window has expired."))
        }
        blockers.append(contentsOf: runStateBlockers(runIDs: runIDs, snapshot: snapshot))

        let relevantEdges = snapshot.edges.filter {
            runIDs.contains($0.runID) || safetyResourceIDs.contains($0.resourceID)
        }
        if relevantEdges.contains(where: { $0.confidence <= .heuristic }) {
            blockers.append(
                blocker(
                    .ambiguousOwnership,
                    "Ownership is heuristic or unknown.",
                    evidence: relevantEdges.flatMap(\.evidence)
                ))
        }
        if safetyResourceIDs.contains(where: {
            hasSharedOwnership(resourceID: $0, snapshot: snapshot)
        }) {
            blockers.append(
                blocker(.sharedResource, "An affected resource is claimed by more than one Run."))
        }
        if hasDirtyWorktree(runIDs: runIDs, resourceID: nil, snapshot: snapshot) {
            blockers.append(blocker(.dirtyWorktree, "An affected worktree has uncommitted changes."))
        }
        let currentOperations = currentFinding.map {
            ActionPlanner.plannedOperations(
                finding: $0,
                affectedResourceIDs: Array(currentAffectedIDs),
                snapshot: snapshot
            )
        }
        if currentFinding == nil
            || currentAffectedIDs != affectedIDs
            || currentAffectedRunIDs != Set(plan.affectedRunIDs)
            || currentOperations != plan.operations
            || safetyResourceIDs.contains(where: {
                resourceIdentityChanged(resourceID: $0, resource: resources[$0], snapshot: snapshot)
            })
            || operationsChanged(
                plan.operations,
                affectedResourceIDs: affectedIDs,
                resources: resources
            )
        {
            blockers.append(
                blocker(.processIdentityChanged, "A planned process, port, or service identity changed."))
        }
        if currentFinding?.actionability != .eligible {
            blockers.append(
                blocker(
                    .capabilityUnavailable,
                    "The refreshed Finding is no longer eligible for action."
                ))
        }
        if hasUnavailableCapability(runIDs: runIDs, snapshot: snapshot) {
            blockers.append(
                blocker(.capabilityUnavailable, "A required Agent capability is unavailable or degraded."))
        }
        return Self.normalized(blockers)
    }

    static func normalized(_ blockers: [PlanBlocker]) -> [PlanBlocker] {
        let order: [PlanBlockerCode] = [
            .staleSnapshot,
            .tokenExpired,
            .activeRun,
            .unknownRun,
            .ambiguousOwnership,
            .sharedResource,
            .dirtyWorktree,
            .processIdentityChanged,
            .capabilityUnavailable,
        ]
        let byCode = Dictionary(grouping: blockers, by: \.code)
        return order.compactMap { code in
            guard let grouped = byCode[code], let first = grouped.first else { return nil }
            return PlanBlocker(
                code: code,
                message: first.message,
                evidence: normalizedEvidence(grouped.flatMap(\.evidence))
            )
        }
    }

    private func isStale(_ snapshot: RuntimeSnapshot, now: Date) -> Bool {
        now.timeIntervalSince(snapshot.observedAt) > Self.maximumSnapshotAge
    }

    private func runStateBlockers(
        runIDs: Set<RunID>,
        snapshot: RuntimeSnapshot
    ) -> [PlanBlocker] {
        let runs = snapshot.runs.filter { runIDs.contains($0.id) }
        var blockers: [PlanBlocker] = []
        if runs.contains(where: { $0.state == .active }) {
            blockers.append(blocker(.activeRun, "An affected Run is active."))
        }
        if runs.contains(where: { $0.state == .unknown }) || runs.count != runIDs.count {
            blockers.append(blocker(.unknownRun, "An affected Run has unknown lifecycle state."))
        }
        return blockers
    }

    private func hasSharedOwnership(resourceID: ResourceID, snapshot: RuntimeSnapshot) -> Bool {
        let owners = ownerRunIDs(for: resourceID, in: snapshot)
        if owners.count > 1 { return true }
        guard case .port(let port) = resourcesByID(snapshot)[resourceID] else { return false }
        return ownerRunIDs(for: port.ownerProcessID, in: snapshot).count > 1
    }

    private func hasDirtyWorktree(
        runIDs: Set<RunID>,
        resourceID: ResourceID?,
        snapshot: RuntimeSnapshot
    ) -> Bool {
        let resources = resourcesByID(snapshot)
        let candidateIDs = Set(
            snapshot.edges.filter { runIDs.contains($0.runID) }.map(\.resourceID)
                + (resourceID.map { [$0] } ?? [])
        )
        return candidateIDs.contains { id in
            guard case .worktree(let worktree) = resources[id] else { return false }
            return worktree.isDirty
        }
    }

    private func hasUnavailableCapability(
        runIDs: Set<RunID>,
        snapshot: RuntimeSnapshot
    ) -> Bool {
        snapshot.runs.contains { run in
            guard runIDs.contains(run.id) else { return false }
            switch run.capability {
            case .available:
                return false
            case .degraded, .unavailable:
                return true
            }
        }
    }

    private func resourceIdentityChanged(
        resourceID: ResourceID,
        resource: Resource?,
        snapshot: RuntimeSnapshot
    ) -> Bool {
        guard let resource else { return true }
        let resources = resourcesByID(snapshot)
        switch resource {
        case .process(let process):
            return ResourceIdentity.process(process.identity) != resourceID
                || process.identity.uid != currentUID
        case .port(let port):
            guard case .process(let owner) = resources[port.ownerProcessID] else { return true }
            return ResourceIdentity.process(owner.identity) != owner.id || owner.identity.uid != currentUID
        case .browser(let browser):
            guard case .process(let process) = resources[browser.processID] else { return true }
            return ResourceIdentity.process(process.identity) != process.id
                || process.identity.uid != currentUID
        case .service(let service):
            return ResourceIdentity.service(label: service.label) != resourceID
        case .worktree:
            return false
        }
    }

    private func operationsChanged(
        _ operations: [PlannedOperation],
        affectedResourceIDs: Set<ResourceID>,
        resources: [ResourceID: Resource]
    ) -> Bool {
        let plannedProcessIDs = Set(
            operations.compactMap { operation -> ResourceID? in
                guard case .terminate(let identity) = operation else { return nil }
                return ResourceIdentity.process(identity)
            })
        if affectedResourceIDs.contains(where: { resourceID in
            guard case .port(let port) = resources[resourceID] else { return false }
            return !plannedProcessIDs.contains(port.ownerProcessID)
        }) {
            return true
        }
        return operations.contains { operation in
            switch operation {
            case .terminate(let identity):
                return !resources.values.contains { resource in
                    guard case .process(let process) = resource else { return false }
                    return process.identity == identity
                        && ResourceIdentity.process(process.identity) == process.id
                        && process.identity.uid == currentUID
                }
            case .launchctl(let label, let action):
                guard
                    let service = resources.values.compactMap({ resource -> ServiceResource? in
                        guard case .service(let service) = resource, service.label == label else { return nil }
                        return service
                    }).first
                else { return true }
                switch LaunchctlAction(rawValue: action) {
                case .bootout:
                    return !["active", "running"].contains(service.status.lowercased())
                case .kickstart:
                    return !["active", "loaded", "running"].contains(service.status.lowercased())
                case nil:
                    return true
                }
            case .agentControl(let agent, let action, let profile, let executableIdentity):
                guard agent == .openClaw, AgentControlAction(rawValue: action) != nil else { return true }
                guard
                    URL(fileURLWithPath: executableIdentity.executablePath).lastPathComponent
                        == "openclaw",
                    executableIdentity.uid == currentUID,
                    resources.values.contains(where: { resource in
                        guard case .process(let process) = resource else { return false }
                        return process.identity == executableIdentity
                            && ResourceIdentity.process(process.identity) == process.id
                    })
                else { return true }
                return profile.map { !Self.validProfile($0) } ?? false
            }
        }
    }

    private func ownerRunIDs(for resourceID: ResourceID, in snapshot: RuntimeSnapshot) -> Set<RunID> {
        Set(snapshot.edges.filter { $0.resourceID == resourceID }.map(\.runID))
    }

    private func resourcesByID(_ snapshot: RuntimeSnapshot) -> [ResourceID: Resource] {
        Dictionary(uniqueKeysWithValues: snapshot.resources.map { ($0.id, $0) })
    }

    private func blocker(
        _ code: PlanBlockerCode,
        _ message: String,
        evidence: [EvidenceReference] = []
    ) -> PlanBlocker {
        PlanBlocker(code: code, message: message, evidence: Self.normalizedEvidence(evidence))
    }

    private static func normalizedEvidence(_ evidence: [EvidenceReference]) -> [EvidenceReference] {
        var keyed: [String: EvidenceReference] = [:]
        for item in evidence {
            let key = "\(item.source)|\(item.key)|\(item.confidence.rawValue)|\(item.observedAt.timeIntervalSince1970)"
            keyed[key] = item
        }
        return keyed.values.sorted {
            ($0.source, $0.key, $0.confidence.rawValue, $0.observedAt)
                < ($1.source, $1.key, $1.confidence.rawValue, $1.observedAt)
        }
    }

    public static func validProfile(_ profile: String) -> Bool {
        !profile.isEmpty
            && profile.count <= 128
            && profile.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
    }
}
