import DemoLab
import Foundation
import GroundControlModel
import RuntimeObserver

struct DemoRuntimeScanner: RuntimeScanning {
    private let base: any RuntimeScanning
    private let registryURL: URL
    private let authority: DemoFixtureAuthority

    init(base: any RuntimeScanning, registryURL: URL, fixtureExecutableURL: URL) {
        self.base = base
        self.registryURL = registryURL
        authority = DemoFixtureAuthority(
            registryURL: registryURL,
            fixtureExecutableURL: fixtureExecutableURL
        )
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
            let registered = run.fixtureProcessIdentities.filter(authority.isAuthorizedPath)
            let live = registered.compactMap { identity -> ProcessObservation? in
                guard authority.isAuthorizedCurrentIdentity(identity) else { return nil }
                return observedByIdentity[identity]
            }
            let registeredFixtures = registered.filter(authority.isFixture)
            let registeredFixturePIDs = Set(registeredFixtures.map(\.pid))
            let liveResourceIDs = Set(live.map(\.resourceID))
            let portOwners = Set(
                batch.ports.filter { run.ports.contains($0.port) }.map(\.ownerProcessID)
            )
            let validatedLive = live.filter { process in
                if authority.isBrowser(process.identity) {
                    return portOwners.contains(process.resourceID)
                        && (registeredFixturePIDs.contains(process.parentPID)
                            || (process.parentPID == 1
                                && registeredFixtures.contains(where: {
                                    !authority.isAuthorizedCurrentIdentity($0)
                                })))
                }
                guard authority.isFixture(process.identity) else { return false }
                return portOwners.contains(process.resourceID)
                    || live.contains(where: {
                        authority.isBrowser($0.identity)
                            && $0.parentPID == process.identity.pid
                            && portOwners.contains($0.resourceID)
                    })
            }
            guard !validatedLive.isEmpty else { continue }
            let registeredLivePIDs = Set(live.map { $0.identity.pid })
            let root = validatedLive.sorted { lhs, rhs in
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
                    source: "demo_runtime",
                    key: validatedLive.map { $0.identity.stableKey }.sorted().joined(separator: ","),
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
                guard authority.isOwnedWorktreePath(path),
                    validatedLive.contains(where: {
                        $0.workingDirectory.map {
                            URL(fileURLWithPath: $0).standardizedFileURL.path
                                == URL(fileURLWithPath: path).standardizedFileURL.path
                        } ?? false
                    })
                        || batch.worktrees.contains(where: {
                            URL(fileURLWithPath: $0.rootPath).standardizedFileURL.path
                                == URL(fileURLWithPath: path).standardizedFileURL.path
                                && !liveResourceIDs.isDisjoint(with: Set($0.sourceProcessIDs))
                        })
                else { continue }
                worktrees.append(
                    WorktreeObservation(
                        rootPath: path,
                        isDirty: true,
                        sourceProcessIDs: validatedLive.map(\.resourceID)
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
