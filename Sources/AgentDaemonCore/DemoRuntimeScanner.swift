import DemoLab
import Foundation
import GroundControlModel
import RuntimeObserver

struct DemoRuntimeScanner: RuntimeScanning {
    private let base: any RuntimeScanning
    private let registryURL: URL

    init(base: any RuntimeScanning, registryURL: URL) {
        self.base = base
        self.registryURL = registryURL
    }

    func scan() async -> ObservationBatch {
        let batch = await base.scan()
        guard FileManager.default.fileExists(atPath: registryURL.path),
            let registry = try? DemoRegistryStore(url: registryURL).read()
        else { return batch }

        let observedByIdentity = Dictionary(grouping: batch.processes, by: \.identity).compactMapValues {
            $0.sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }.first
        }
        var identities: [AgentIdentityObservation] = []
        var worktrees = batch.worktrees
        var errors = batch.capabilityErrors

        for run in registry.runs.sorted(by: { $0.runID.rawValue < $1.runID.rawValue }) {
            let live = run.fixtureProcessIdentities.compactMap { observedByIdentity[$0] }
            let registeredLivePIDs = Set(live.map { $0.identity.pid })
            let root = live.sorted { lhs, rhs in
                let lhsHasRegisteredParent = registeredLivePIDs.contains(lhs.parentPID)
                let rhsHasRegisteredParent = registeredLivePIDs.contains(rhs.parentPID)
                if lhsHasRegisteredParent != rhsHasRegisteredParent {
                    return !lhsHasRegisteredParent
                }
                return lhs.identity.pid < rhs.identity.pid
            }.first
            let externalID =
                run.runID.rawValue.hasPrefix("demo:")
                ? String(run.runID.rawValue.dropFirst("demo:".count))
                : run.runID.rawValue
            let evidence = [
                EvidenceReference(
                    source: "demo_registry",
                    key: run.runID.rawValue,
                    confidence: .verified,
                    observedAt: batch.observedAt
                )
            ]
            identities.append(
                AgentIdentityObservation(
                    agentKind: .demo,
                    externalID: externalID,
                    displayName: run.runID.rawValue,
                    lifecycle: run.intendedLifecycle,
                    rootProcessIdentity: root?.identity,
                    workingDirectory: run.worktreePaths.sorted().first,
                    evidence: evidence
                )
            )
            for path in run.worktreePaths.sorted() {
                worktrees.append(
                    WorktreeObservation(
                        rootPath: path,
                        isDirty: true,
                        sourceProcessIDs: live.map(\.resourceID)
                    )
                )
            }
            if run.runID.rawValue.contains("adapterTimeout") {
                errors.append(
                    CapabilityError(
                        capability: "demo_adapter",
                        code: "timed_out",
                        message: "demo adapter observation unavailable"
                    )
                )
            }
        }

        return ObservationBatch(
            observedAt: batch.observedAt,
            processes: batch.processes,
            ports: batch.ports,
            services: batch.services,
            worktrees: worktrees,
            identities: batch.identities + identities,
            capabilityErrors: errors
        )
    }
}
