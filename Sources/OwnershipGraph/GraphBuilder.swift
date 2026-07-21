import Foundation
import GroundControlModel
import RuntimeObserver

public protocol GraphBuilding: Sendable {
    func build(
        batch: ObservationBatch,
        previous: ResourceOwnershipGraph?
    ) throws -> ResourceOwnershipGraph
}

public struct GraphBuilder: GraphBuilding, Sendable {
    private struct ObservedProcess {
        let observation: ProcessObservation
        let id: ResourceID
        let observedIDs: Set<ResourceID>
        let parentPIDs: Set<Int32>
        let isOwnershipContradictory: Bool
    }

    private struct CanonicalService {
        let observation: ServiceObservation
        let ownerPIDs: Set<Int32>
        let hasOwnerlessObservation: Bool
        let isOwnershipContradictory: Bool
    }

    private struct CanonicalIdentity {
        let observation: AgentIdentityObservation
        let claimedRootProcessIdentities: Set<ProcessIdentity>
        let isOwnershipContradictory: Bool
    }

    private struct RunDraft {
        let id: RunID
        let agentKind: AgentKind
        let externalID: String?
        let displayName: String
        let lifecycle: RunLifecycle
        let startedAt: Date?
        let lastObservedAt: Date
        let workingDirectory: String?
        let capability: AdapterCapability
        let identityEvidence: [EvidenceReference]
    }

    private struct EdgeKey: Hashable {
        let runID: RunID
        let resourceID: ResourceID
        let kind: String
    }

    private struct EdgeDraft {
        var confidence: ConfidenceTier
        var evidenceByKey: [String: EvidenceReference]
        var weakSources: Set<String>

        mutating func merge(
            confidence candidate: ConfidenceTier,
            evidence: [EvidenceReference],
            weakSource: String?
        ) {
            confidence = max(confidence, candidate)
            if let weakSource {
                weakSources.insert(weakSource)
            }
            for item in evidence {
                let key = "\(item.source)\u{0}\(item.key)"
                guard let existing = evidenceByKey[key] else {
                    evidenceByKey[key] = item
                    continue
                }
                if item.confidence > existing.confidence
                    || (item.confidence == existing.confidence
                        && item.observedAt > existing.observedAt)
                {
                    evidenceByKey[key] = item
                }
            }
            if confidence == .heuristic && weakSources.count >= 2 {
                confidence = .corroborated
            }
        }
    }

    public init() {}

    public func build(
        batch: ObservationBatch,
        previous: ResourceOwnershipGraph?
    ) throws -> ResourceOwnershipGraph {
        let processes = canonicalProcesses(batch.processes)
        let processByIdentity = Dictionary(
            uniqueKeysWithValues: processes.map { ($0.observation.identity, $0) }
        )
        let processByObservedID = processesByObservedID(processes)
        let processByCanonicalID = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) })
        let processesByPID = groupedProcessesByPID(processes)
        let uniqueProcessByPID = uniqueProcessesByPID(processesByPID)
        let contradictoryProcessIDs = ownershipContradictoryProcessIDs(
            processes,
            processesByPID: processesByPID
        )
        let services = canonicalServices(batch.services)
        let worktrees = canonicalWorktrees(batch.worktrees)
        let identities = canonicalIdentities(batch.identities)
        let contradictoryRunIDs = Set(
            identities.filter(\.isOwnershipContradictory).map {
                RunID("\($0.observation.agentKind.rawValue):\($0.observation.externalID)")
            })
        var contradictoryResourceIDs = contradictoryProcessIDs
        contradictoryResourceIDs.formUnion(
            contradictoryProcessIDs.map(ResourceIdentity.browser(processID:))
        )
        contradictoryResourceIDs.formUnion(
            services.filter(\.isOwnershipContradictory).map {
                ResourceIdentity.service(label: $0.observation.label)
            })
        let claimedOfficialProcessIDs = Set(
            identities.flatMap(\.claimedRootProcessIdentities).map(ResourceIdentity.process)
        )

        var resources = Dictionary(
            uniqueKeysWithValues: processes.map { process in
                (
                    process.id,
                    Resource.process(
                        ProcessResource(
                            id: process.id,
                            identity: process.observation.identity,
                            parentPID: process.observation.parentPID,
                            commandName: process.observation.commandName,
                            cpuPercent: process.observation.cpuPercent,
                            residentBytes: process.observation.residentBytes,
                            workingDirectory: process.observation.workingDirectory
                        ))
                )
            })
        addBrowserResources(processes: processes, resources: &resources)
        addPortResources(
            observations: batch.ports,
            processByObservedID: processByObservedID,
            processByCanonicalID: processByCanonicalID,
            resources: &resources
        )
        addServiceResources(services, resources: &resources)
        addWorktreeResources(worktrees, resources: &resources)

        var runs: [RunID: RunDraft] = [:]
        var edges: [EdgeKey: EdgeDraft] = [:]

        for canonicalIdentity in identities {
            let identity = canonicalIdentity.observation
            let runID = RunID("\(identity.agentKind.rawValue):\(identity.externalID)")
            var evidence = normalizedIdentityEvidence(identity, observedAt: batch.observedAt)
            if canonicalIdentity.isOwnershipContradictory {
                evidence.append(
                    contradictionEvidence(key: runID.rawValue, observedAt: batch.observedAt)
                )
            }
            let root = identity.rootProcessIdentity.flatMap { processByIdentity[$0] }
            runs[runID] = RunDraft(
                id: runID,
                agentKind: identity.agentKind,
                externalID: identity.externalID,
                displayName: identity.displayName,
                lifecycle: identity.lifecycle,
                startedAt: identity.rootProcessIdentity?.startedAt,
                lastObservedAt: batch.observedAt,
                workingDirectory: identity.workingDirectory,
                capability: .available,
                identityEvidence: evidence
            )
            guard let root else { continue }
            addProcessTree(
                runID: runID,
                root: root,
                identityEvidence: evidence,
                processes: processes,
                processesByPID: processesByPID,
                contradictoryProcessIDs: contradictoryProcessIDs,
                forceUnknown: canonicalIdentity.isOwnershipContradictory,
                resources: resources,
                edges: &edges,
                observedAt: batch.observedAt
            )
        }

        carryStableOwnership(
            previous: previous,
            currentResources: resources,
            contradictoryRunIDs: contradictoryRunIDs,
            contradictoryResourceIDs: contradictoryResourceIDs,
            currentRuns: &runs,
            edges: &edges,
            observedAt: batch.observedAt
        )

        addGenericRuns(
            processes: processes,
            processesByPID: processesByPID,
            contradictoryProcessIDs: contradictoryProcessIDs,
            claimedOfficialProcessIDs: claimedOfficialProcessIDs,
            resources: resources,
            observedAt: batch.observedAt,
            runs: &runs,
            edges: &edges
        )
        attachPorts(
            batch.ports,
            processByObservedID: processByObservedID,
            processByCanonicalID: processByCanonicalID,
            observedAt: batch.observedAt,
            edges: &edges
        )
        attachServices(
            services,
            processByPID: uniqueProcessByPID,
            runs: runs,
            observedAt: batch.observedAt,
            edges: &edges
        )
        attachWorktrees(
            worktrees,
            processes: processes,
            runs: runs,
            observedAt: batch.observedAt,
            edges: &edges
        )

        markContradictorySingleOwnerEdgesUnknown(resources: resources, edges: &edges)
        markObservedContradictionsUnknown(
            runIDs: contradictoryRunIDs,
            resourceIDs: contradictoryResourceIDs,
            observedAt: batch.observedAt,
            edges: &edges
        )
        let ownershipEdges = finalizedEdges(edges)
        let runValues = finalizedRuns(runs, edges: ownershipEdges)
        return ResourceOwnershipGraph(
            runs: runValues,
            resources: Array(resources.values),
            edges: ownershipEdges
        )
    }

    private func canonicalProcesses(_ observations: [ProcessObservation]) -> [ObservedProcess] {
        let grouped = Dictionary(grouping: observations) {
            ResourceIdentity.process($0.identity)
        }
        return grouped.compactMap { id, candidates in
            guard let selected = candidates.sorted(by: Self.processObservationComesBefore).first else {
                return nil
            }
            let ownershipFingerprints = Set(
                candidates.map { observation in
                    let cwd = observation.workingDirectory.map(ResourceIdentity.standardizedPath) ?? "<nil>"
                    return
                        "\(observation.resourceID.rawValue)\u{0}\(observation.parentPID)\u{0}\(observation.commandName)\u{0}\(cwd)"
                })
            return ObservedProcess(
                observation: selected,
                id: id,
                observedIDs: Set(candidates.map(\.resourceID)),
                parentPIDs: Set(candidates.map(\.parentPID)),
                isOwnershipContradictory: ownershipFingerprints.count > 1
            )
        }.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    private func processesByObservedID(
        _ processes: [ObservedProcess]
    ) -> [ResourceID: ObservedProcess] {
        var result: [ResourceID: ObservedProcess] = [:]
        for process in processes.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
            for observedID in process.observedIDs.sorted(by: { $0.rawValue < $1.rawValue })
            where result[observedID] == nil {
                result[observedID] = process
            }
        }
        return result
    }

    private func ownershipContradictoryProcessIDs(
        _ processes: [ObservedProcess],
        processesByPID: [Int32: [ObservedProcess]]
    ) -> Set<ResourceID> {
        var result = Set(processes.filter(\.isOwnershipContradictory).map(\.id))
        var canonicalIDsByObservedID: [ResourceID: Set<ResourceID>] = [:]
        for process in processes {
            for observedID in process.observedIDs {
                canonicalIDsByObservedID[observedID, default: []].insert(process.id)
            }
        }
        for canonicalIDs in canonicalIDsByObservedID.values where canonicalIDs.count > 1 {
            result.formUnion(canonicalIDs)
        }
        for candidates in processesByPID.values where candidates.count > 1 {
            result.formUnion(candidates.map(\.id))
        }
        return result
    }

    private func groupedProcessesByPID(
        _ processes: [ObservedProcess]
    ) -> [Int32: [ObservedProcess]] {
        Dictionary(grouping: processes, by: { $0.observation.identity.pid }).mapValues {
            $0.sorted { $0.id.rawValue < $1.id.rawValue }
        }
    }

    private func uniqueProcessesByPID(
        _ processesByPID: [Int32: [ObservedProcess]]
    ) -> [Int32: ObservedProcess] {
        processesByPID.compactMapValues { candidates in
            candidates.count == 1 ? candidates[0] : nil
        }
    }

    private func canonicalWorktrees(_ observations: [WorktreeObservation]) -> [WorktreeObservation] {
        let grouped = Dictionary(grouping: observations) {
            ResourceIdentity.standardizedPath($0.rootPath)
        }
        return grouped.map { root, candidates in
            WorktreeObservation(
                rootPath: root,
                isDirty: candidates.contains(where: \.isDirty),
                sourceProcessIDs: Array(Set(candidates.flatMap(\.sourceProcessIDs))).sorted {
                    $0.rawValue < $1.rawValue
                }
            )
        }.sorted(by: Self.worktreeObservationComesBefore)
    }

    private func canonicalServices(_ observations: [ServiceObservation]) -> [CanonicalService] {
        let grouped = Dictionary(grouping: observations) {
            ResourceIdentity.service(label: $0.label)
        }
        return grouped.compactMap { _, candidates in
            guard let selected = candidates.sorted(by: Self.serviceObservationComesBefore).first else {
                return nil
            }
            let statuses = Set(candidates.map { $0.status.lowercased() })
            let owners = Set(candidates.map(\.ownerPID))
            return CanonicalService(
                observation: selected,
                ownerPIDs: Set(candidates.compactMap(\.ownerPID)),
                hasOwnerlessObservation: candidates.contains { $0.ownerPID == nil },
                isOwnershipContradictory: statuses.count > 1 || owners.count > 1
            )
        }.sorted {
            Self.serviceObservationComesBefore($0.observation, $1.observation)
        }
    }

    private func canonicalIdentities(
        _ observations: [AgentIdentityObservation]
    ) -> [CanonicalIdentity] {
        let grouped = Dictionary(grouping: observations) {
            "\($0.agentKind.rawValue)\u{0}\($0.externalID)"
        }
        return grouped.compactMap { _, candidates in
            guard let selected = candidates.sorted(by: Self.identityComesBefore).first else {
                return nil
            }
            let lifecycles = Set(candidates.map { $0.lifecycle.rawValue })
            let roots = Set(candidates.map(\.rootProcessIdentity))
            let workingDirectories = Set(
                candidates.map { $0.workingDirectory.map(ResourceIdentity.standardizedPath) }
            )
            let isOwnershipContradictory =
                lifecycles.count > 1 || roots.count > 1 || workingDirectories.count > 1
            return CanonicalIdentity(
                observation: AgentIdentityObservation(
                    agentKind: selected.agentKind,
                    externalID: selected.externalID,
                    displayName: candidates.map(\.displayName).min() ?? selected.displayName,
                    lifecycle: isOwnershipContradictory ? .unavailable : selected.lifecycle,
                    rootProcessIdentity: roots.count == 1 ? selected.rootProcessIdentity : nil,
                    workingDirectory: workingDirectories.count == 1
                        ? selected.workingDirectory : nil,
                    evidence: Self.mergedEvidence(candidates.flatMap(\.evidence))
                ),
                claimedRootProcessIdentities: Set(candidates.compactMap(\.rootProcessIdentity)),
                isOwnershipContradictory: isOwnershipContradictory
            )
        }.sorted {
            Self.identityComesBefore($0.observation, $1.observation)
        }
    }

    private func addBrowserResources(
        processes: [ObservedProcess],
        resources: inout [ResourceID: Resource]
    ) {
        for process in processes {
            guard let family = Self.browserFamily(process.observation.identity.executablePath) else {
                continue
            }
            let id = ResourceIdentity.browser(processID: process.id)
            resources[id] = .browser(
                BrowserResource(
                    id: id,
                    processID: process.id,
                    family: family,
                    externalSessionID: nil
                ))
        }
    }

    private func addPortResources(
        observations: [PortObservation],
        processByObservedID: [ResourceID: ObservedProcess],
        processByCanonicalID: [ResourceID: ObservedProcess],
        resources: inout [ResourceID: Resource]
    ) {
        let grouped = Dictionary(grouping: observations) { observation in
            ResourceIdentity.port(
                transport: observation.transport,
                address: observation.localAddress,
                port: observation.port
            )
        }
        for (id, candidates) in grouped {
            let sorted = candidates.sorted { lhs, rhs in
                let leftOwner =
                    canonicalProcessID(
                        lhs.ownerProcessID,
                        observed: processByObservedID,
                        canonical: processByCanonicalID
                    )?.rawValue ?? lhs.ownerProcessID.rawValue
                let rightOwner =
                    canonicalProcessID(
                        rhs.ownerProcessID,
                        observed: processByObservedID,
                        canonical: processByCanonicalID
                    )?.rawValue ?? rhs.ownerProcessID.rawValue
                return leftOwner < rightOwner
            }
            guard let selected = sorted.first,
                let ownerID = canonicalProcessID(
                    selected.ownerProcessID,
                    observed: processByObservedID,
                    canonical: processByCanonicalID
                )
            else { continue }
            resources[id] = .port(
                PortResource(
                    id: id,
                    transport: selected.transport.lowercased(),
                    localAddress: normalizedPortAddress(from: id),
                    port: selected.port,
                    ownerProcessID: ownerID
                ))
        }
    }

    private func addServiceResources(
        _ services: [CanonicalService],
        resources: inout [ResourceID: Resource]
    ) {
        for service in services {
            let observation = service.observation
            let id = ResourceIdentity.service(label: observation.label)
            resources[id] = .service(
                ServiceResource(
                    id: id,
                    label: observation.label,
                    status: observation.status,
                    ownerPID: observation.ownerPID
                ))
        }
    }

    private func addWorktreeResources(
        _ observations: [WorktreeObservation],
        resources: inout [ResourceID: Resource]
    ) {
        for observation in observations.sorted(by: Self.worktreeObservationComesBefore) {
            let root = ResourceIdentity.standardizedPath(observation.rootPath)
            let id = ResourceIdentity.worktree(rootPath: root)
            if resources[id] == nil {
                resources[id] = .worktree(
                    WorktreeResource(id: id, rootPath: root, isDirty: observation.isDirty)
                )
            }
        }
    }

    private func addProcessTree(
        runID: RunID,
        root: ObservedProcess,
        identityEvidence: [EvidenceReference],
        processes: [ObservedProcess],
        processesByPID: [Int32: [ObservedProcess]],
        contradictoryProcessIDs: Set<ResourceID>,
        forceUnknown: Bool,
        resources: [ResourceID: Resource],
        edges: inout [EdgeKey: EdgeDraft],
        observedAt: Date
    ) {
        let rootIsContradictory = forceUnknown || contradictoryProcessIDs.contains(root.id)
        let rootEvidence =
            rootIsContradictory
            ? identityEvidence + [contradictionEvidence(key: root.id.rawValue, observedAt: observedAt)]
            : identityEvidence
        addEdge(
            runID: runID,
            resourceID: root.id,
            kind: "identityMatches",
            confidence: rootIsContradictory ? .unknown : .verified,
            evidence: rootEvidence,
            edges: &edges
        )
        for process in descendants(
            of: root,
            processes: processes,
            processesByPID: processesByPID
        ) {
            let parentEvidence = process.parentPIDs.sorted().map { parentPID in
                EvidenceReference(
                    source: "process_parent",
                    key: "\(process.observation.identity.pid)->\(parentPID)",
                    confidence: .verified,
                    observedAt: observedAt
                )
            }
            let parentContradictionEvidence = process.parentPIDs.sorted().flatMap { parentPID in
                let candidates = processesByPID[parentPID] ?? []
                guard candidates.count > 1 else { return [EvidenceReference]() }
                return candidates.map { candidate in
                    contradictionEvidence(
                        key: "parent-pid:\(parentPID):\(candidate.id.rawValue)",
                        observedAt: observedAt
                    )
                }
            }
            let isContradictory =
                forceUnknown
                || lineageContainsOwnershipContradiction(
                    process,
                    root: root,
                    processesByPID: processesByPID,
                    contradictoryProcessIDs: contradictoryProcessIDs
                )
            let evidence =
                identityEvidence + parentEvidence + parentContradictionEvidence
                + (isContradictory
                    ? [contradictionEvidence(key: process.id.rawValue, observedAt: observedAt)] : [])
            addEdge(
                runID: runID,
                resourceID: process.id,
                kind: "spawnedBy",
                confidence: isContradictory ? .unknown : .verified,
                evidence: evidence,
                edges: &edges
            )
            let browserID = ResourceIdentity.browser(processID: process.id)
            if resources[browserID] != nil {
                addEdge(
                    runID: runID,
                    resourceID: browserID,
                    kind: "ownedBy",
                    confidence: isContradictory ? .unknown : .verified,
                    evidence: evidence,
                    edges: &edges
                )
            }
        }
        let rootBrowserID = ResourceIdentity.browser(processID: root.id)
        if resources[rootBrowserID] != nil {
            addEdge(
                runID: runID,
                resourceID: rootBrowserID,
                kind: "ownedBy",
                confidence: rootIsContradictory ? .unknown : .verified,
                evidence: rootEvidence,
                edges: &edges
            )
        }
    }

    private func descendants(
        of root: ObservedProcess,
        processes: [ObservedProcess],
        processesByPID: [Int32: [ObservedProcess]]
    ) -> [ObservedProcess] {
        processes.filter { candidate in
            guard candidate.id != root.id else { return false }
            var pending = [candidate]
            var visited: Set<ResourceID> = []
            while let current = pending.popLast() {
                guard visited.insert(current.id).inserted else { continue }
                for parentPID in current.parentPIDs.sorted() {
                    for parent in processesByPID[parentPID] ?? [] {
                        if parent.id == root.id { return true }
                        pending.append(parent)
                    }
                }
            }
            return false
        }.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    private func lineageContainsOwnershipContradiction(
        _ process: ObservedProcess,
        root: ObservedProcess,
        processesByPID: [Int32: [ObservedProcess]],
        contradictoryProcessIDs: Set<ResourceID>
    ) -> Bool {
        if contradictoryProcessIDs.contains(root.id) { return true }
        var pending = [process]
        var visited: Set<ResourceID> = []
        while let current = pending.popLast() {
            guard visited.insert(current.id).inserted else { continue }
            if contradictoryProcessIDs.contains(current.id) { return true }
            if current.id == root.id { continue }
            for parentPID in current.parentPIDs.sorted() {
                pending.append(contentsOf: processesByPID[parentPID] ?? [])
            }
        }
        return false
    }

    private func carryStableOwnership(
        previous: ResourceOwnershipGraph?,
        currentResources: [ResourceID: Resource],
        contradictoryRunIDs: Set<RunID>,
        contradictoryResourceIDs: Set<ResourceID>,
        currentRuns: inout [RunID: RunDraft],
        edges: inout [EdgeKey: EdgeDraft],
        observedAt: Date
    ) {
        guard let previous else { return }
        let previousRuns = Dictionary(uniqueKeysWithValues: previous.runs.map { ($0.id, $0) })
        for edge in previous.edges {
            guard let resource = currentResources[edge.resourceID] else { continue }
            switch resource {
            case .process, .browser, .worktree:
                break
            case .port, .service:
                continue
            }
            let isContradictory =
                contradictoryRunIDs.contains(edge.runID)
                || contradictoryResourceIDs.contains(edge.resourceID)
            let continuity = EvidenceReference(
                source: "snapshot_continuity",
                key: edge.resourceID.rawValue,
                confidence: isContradictory ? .unknown : .corroborated,
                observedAt: observedAt
            )
            let contradiction =
                isContradictory
                ? [contradictionEvidence(key: edge.resourceID.rawValue, observedAt: observedAt)]
                : []
            addEdge(
                runID: edge.runID,
                resourceID: edge.resourceID,
                kind: edge.kind,
                confidence: isContradictory ? .unknown : edge.confidence,
                evidence: edge.evidence + [continuity] + contradiction,
                edges: &edges
            )
            if currentRuns[edge.runID] == nil, let previousRun = previousRuns[edge.runID] {
                currentRuns[edge.runID] = RunDraft(
                    id: previousRun.id,
                    agentKind: previousRun.agentKind,
                    externalID: previousRun.externalID,
                    displayName: previousRun.displayName,
                    lifecycle: .unavailable,
                    startedAt: previousRun.startedAt,
                    lastObservedAt: observedAt,
                    workingDirectory: previousRun.workingDirectory,
                    capability: previousRun.capability,
                    identityEvidence: []
                )
            }
        }
    }

    private func addGenericRuns(
        processes: [ObservedProcess],
        processesByPID: [Int32: [ObservedProcess]],
        contradictoryProcessIDs: Set<ResourceID>,
        claimedOfficialProcessIDs: Set<ResourceID>,
        resources: [ResourceID: Resource],
        observedAt: Date,
        runs: inout [RunID: RunDraft],
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        let alreadyOwned = Set(edges.keys.map(\.resourceID))
        let roots = processes.filter { process in
            !alreadyOwned.contains(process.id)
                && !claimedOfficialProcessIDs.contains(process.id)
                && process.parentPIDs.allSatisfy { (processesByPID[$0] ?? []).isEmpty }
                && Self.browserFamily(process.observation.identity.executablePath) == nil
        }
        for root in roots.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
            let runID = RunID("generic:" + ResourceIdentity.sha256(root.observation.identity.stableKey))
            let isContradictory = contradictoryProcessIDs.contains(root.id)
            var evidence = [
                EvidenceReference(
                    source: "process_identity",
                    key: root.observation.identity.stableKey,
                    confidence: .verified,
                    observedAt: observedAt
                )
            ]
            if isContradictory {
                evidence.append(
                    contradictionEvidence(key: root.id.rawValue, observedAt: observedAt)
                )
            }
            runs[runID] = RunDraft(
                id: runID,
                agentKind: .generic,
                externalID: nil,
                displayName: root.observation.commandName,
                lifecycle: isContradictory ? .unavailable : .live,
                startedAt: root.observation.identity.startedAt,
                lastObservedAt: observedAt,
                workingDirectory: root.observation.workingDirectory,
                capability: .unavailable(reason: "official identity unavailable"),
                identityEvidence: evidence
            )
            addProcessTree(
                runID: runID,
                root: root,
                identityEvidence: evidence,
                processes: processes,
                processesByPID: processesByPID,
                contradictoryProcessIDs: contradictoryProcessIDs,
                forceUnknown: isContradictory,
                resources: resources,
                edges: &edges,
                observedAt: observedAt
            )
        }
    }

    private func attachPorts(
        _ observations: [PortObservation],
        processByObservedID: [ResourceID: ObservedProcess],
        processByCanonicalID: [ResourceID: ObservedProcess],
        observedAt: Date,
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        for observation in observations.sorted(by: Self.portObservationComesBefore) {
            guard
                let ownerID = canonicalProcessID(
                    observation.ownerProcessID,
                    observed: processByObservedID,
                    canonical: processByCanonicalID
                )
            else { continue }
            let owners = edges.filter { $0.key.resourceID == ownerID }
            let portID = ResourceIdentity.port(
                transport: observation.transport,
                address: observation.localAddress,
                port: observation.port
            )
            for (key, owner) in owners {
                let evidence = EvidenceReference(
                    source: "port_owner",
                    key: ownerID.rawValue,
                    confidence: .verified,
                    observedAt: observedAt
                )
                addEdge(
                    runID: key.runID,
                    resourceID: portID,
                    kind: "listensOn",
                    confidence: owner.confidence,
                    evidence: Array(owner.evidenceByKey.values) + [evidence],
                    edges: &edges
                )
            }
        }
    }

    private func attachServices(
        _ services: [CanonicalService],
        processByPID: [Int32: ObservedProcess],
        runs: [RunID: RunDraft],
        observedAt: Date,
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        for service in services {
            let observation = service.observation
            let serviceID = ResourceIdentity.service(label: observation.label)
            let contradiction =
                service.isOwnershipContradictory
                ? [contradictionEvidence(key: serviceID.rawValue, observedAt: observedAt)]
                : []
            var attachedToObservedOwner = false
            for ownerPID in service.ownerPIDs.sorted() {
                guard let process = processByPID[ownerPID] else { continue }
                attachedToObservedOwner = true
                for (key, processEdge) in edges.filter({ $0.key.resourceID == process.id }) {
                    let evidence = EvidenceReference(
                        source: "service_owner",
                        key: "pid:\(ownerPID)",
                        confidence: .verified,
                        observedAt: observedAt
                    )
                    addEdge(
                        runID: key.runID,
                        resourceID: serviceID,
                        kind: "managedBy",
                        confidence: service.isOwnershipContradictory
                            ? .unknown : processEdge.confidence,
                        evidence: Array(processEdge.evidenceByKey.values) + [evidence]
                            + contradiction,
                        edges: &edges
                    )
                }
            }
            guard service.hasOwnerlessObservation || !attachedToObservedOwner else { continue }
            for run in runs.values where Self.label(observation.label, matches: run.agentKind) {
                let evidence = EvidenceReference(
                    source: "service_label",
                    key: observation.label,
                    confidence: .heuristic,
                    observedAt: observedAt
                )
                addEdge(
                    runID: run.id,
                    resourceID: serviceID,
                    kind: "managedBy",
                    confidence: service.isOwnershipContradictory ? .unknown : .heuristic,
                    evidence: run.identityEvidence + [evidence] + contradiction,
                    weakSource: "service_label",
                    edges: &edges
                )
            }
        }
    }

    private func attachWorktrees(
        _ observations: [WorktreeObservation],
        processes: [ObservedProcess],
        runs: [RunID: RunDraft],
        observedAt: Date,
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        let roots = observations.map { observation in
            (observation, ResourceIdentity.standardizedPath(observation.rootPath))
        }
        for process in processes {
            var matches: [(WorktreeObservation, String, Bool)] = []
            if let cwd = process.observation.workingDirectory {
                let standardizedCWD = ResourceIdentity.standardizedPath(cwd)
                matches.append(
                    contentsOf: roots.compactMap { observation, root in
                        Self.path(standardizedCWD, isContainedIn: root)
                            ? (observation, root, true) : nil
                    })
            }
            for (observation, root) in roots
            where observation.sourceProcessIDs.contains(process.observation.resourceID)
                || observation.sourceProcessIDs.contains(process.id)
            {
                matches.append((observation, root, false))
            }
            guard
                let longest = matches.sorted(by: { lhs, rhs in
                    if lhs.1.count != rhs.1.count { return lhs.1.count > rhs.1.count }
                    return lhs.1 < rhs.1
                }).first
            else { continue }
            let worktreeID = ResourceIdentity.worktree(rootPath: longest.1)
            for (key, processEdge) in edges.filter({ $0.key.resourceID == process.id }) {
                let exactSource =
                    longest.0.sourceProcessIDs.contains(process.observation.resourceID)
                    || longest.0.sourceProcessIDs.contains(process.id)
                let linkEvidence = EvidenceReference(
                    source: exactSource ? "worktree_process" : "worktree_path",
                    key: longest.1,
                    confidence: exactSource ? .verified : .heuristic,
                    observedAt: observedAt
                )
                let confidence = exactSource ? processEdge.confidence : min(processEdge.confidence, .heuristic)
                addEdge(
                    runID: key.runID,
                    resourceID: worktreeID,
                    kind: "usesWorktree",
                    confidence: confidence,
                    evidence: Array(processEdge.evidenceByKey.values) + [linkEvidence],
                    weakSource: exactSource ? nil : "worktree_path",
                    edges: &edges
                )
            }
        }
        for run in runs.values where run.externalID != nil {
            guard let workingDirectory = run.workingDirectory else { continue }
            let path = ResourceIdentity.standardizedPath(workingDirectory)
            guard
                let longest = roots.filter({ Self.path(path, isContainedIn: $0.1) }).sorted(by: {
                    if $0.1.count != $1.1.count { return $0.1.count > $1.1.count }
                    return $0.1 < $1.1
                }).first
            else { continue }
            let worktreeID = ResourceIdentity.worktree(rootPath: longest.1)
            let evidence = EvidenceReference(
                source: "run_working_directory",
                key: longest.1,
                confidence: .heuristic,
                observedAt: observedAt
            )
            addEdge(
                runID: run.id,
                resourceID: worktreeID,
                kind: "usesWorktree",
                confidence: .heuristic,
                evidence: run.identityEvidence + [evidence],
                weakSource: "run_working_directory",
                edges: &edges
            )
        }
    }

    private func markContradictorySingleOwnerEdgesUnknown(
        resources: [ResourceID: Resource],
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        let singleOwnerResourceIDs = Set(
            resources.compactMap { id, resource -> ResourceID? in
                switch resource {
                case .process, .service, .browser:
                    id
                case .port, .worktree:
                    nil
                }
            })
        for resourceID in singleOwnerResourceIDs {
            let keys = edges.keys.filter { $0.resourceID == resourceID }
            guard Set(keys.map(\.runID)).count > 1 else { continue }
            for key in keys {
                edges[key]?.confidence = .unknown
            }
        }
    }

    private func markObservedContradictionsUnknown(
        runIDs: Set<RunID>,
        resourceIDs: Set<ResourceID>,
        observedAt: Date,
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        let keys = edges.keys.filter {
            runIDs.contains($0.runID) || resourceIDs.contains($0.resourceID)
        }
        for key in keys {
            let evidenceKey =
                runIDs.contains(key.runID)
                ? key.runID.rawValue : key.resourceID.rawValue
            edges[key]?.merge(
                confidence: .unknown,
                evidence: [contradictionEvidence(key: evidenceKey, observedAt: observedAt)],
                weakSource: nil
            )
            edges[key]?.confidence = .unknown
        }
    }

    private func finalizedEdges(_ drafts: [EdgeKey: EdgeDraft]) -> [OwnershipEdge] {
        drafts.map { key, draft in
            OwnershipEdge(
                runID: key.runID,
                resourceID: key.resourceID,
                kind: key.kind,
                confidence: draft.confidence,
                evidence: draft.evidenceByKey.values.sorted(by: Self.evidenceComesBefore)
            )
        }
    }

    private func finalizedRuns(
        _ drafts: [RunID: RunDraft],
        edges: [OwnershipEdge]
    ) -> [AgentRun] {
        drafts.values.map { draft in
            AgentRun(
                id: draft.id,
                agentKind: draft.agentKind,
                externalID: draft.externalID,
                displayName: draft.displayName,
                lifecycle: draft.lifecycle,
                state: .unknown,
                startedAt: draft.startedAt,
                lastObservedAt: draft.lastObservedAt,
                workingDirectory: draft.workingDirectory,
                resourceIDs: edges.filter { $0.runID == draft.id }.map(\.resourceID),
                findingIDs: [],
                capability: draft.capability
            )
        }
    }

    private func addEdge(
        runID: RunID,
        resourceID: ResourceID,
        kind: String,
        confidence: ConfidenceTier,
        evidence: [EvidenceReference],
        weakSource: String? = nil,
        edges: inout [EdgeKey: EdgeDraft]
    ) {
        let key = EdgeKey(runID: runID, resourceID: resourceID, kind: kind)
        if edges[key] == nil {
            edges[key] = EdgeDraft(confidence: confidence, evidenceByKey: [:], weakSources: [])
        }
        edges[key]?.merge(confidence: confidence, evidence: evidence, weakSource: weakSource)
    }

    private func normalizedIdentityEvidence(
        _ identity: AgentIdentityObservation,
        observedAt: Date
    ) -> [EvidenceReference] {
        if !identity.evidence.isEmpty {
            return identity.evidence
        }
        return [
            EvidenceReference(
                source: identity.agentKind.rawValue,
                key: identity.externalID,
                confidence: .verified,
                observedAt: observedAt
            )
        ]
    }

    private func contradictionEvidence(key: String, observedAt: Date) -> EvidenceReference {
        EvidenceReference(
            source: "observation_contradiction",
            key: key,
            confidence: .unknown,
            observedAt: observedAt
        )
    }

    private func canonicalProcessID(
        _ id: ResourceID,
        observed: [ResourceID: ObservedProcess],
        canonical: [ResourceID: ObservedProcess]
    ) -> ResourceID? {
        observed[id]?.id ?? canonical[id]?.id
    }

    private func normalizedPortAddress(from id: ResourceID) -> String {
        let value = id.rawValue.dropFirst("port:".count)
        guard let lastColon = value.lastIndex(of: ":") else { return "" }
        let transportAndAddress = value[..<lastColon]
        guard let firstColon = transportAndAddress.firstIndex(of: ":") else { return "" }
        return String(transportAndAddress[transportAndAddress.index(after: firstColon)...])
    }

    private static func browserFamily(_ executablePath: String) -> String? {
        switch URL(fileURLWithPath: executablePath).lastPathComponent.lowercased() {
        case "chrome", "google chrome":
            "chrome"
        case "chromium":
            "chromium"
        case "agent-browser":
            "agent-browser"
        case "brave browser":
            "brave"
        case "microsoft edge":
            "edge"
        default:
            nil
        }
    }

    private static func label(_ label: String, matches agentKind: AgentKind) -> Bool {
        let lower = label.lowercased()
        return switch agentKind {
        case .codex:
            lower.contains("codex")
        case .openClaw:
            lower.contains("openclaw")
        case .hermes:
            lower.contains("hermes")
        case .generic, .demo:
            false
        }
    }

    private static func path(_ path: String, isContainedIn root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func identityComesBefore(
        _ lhs: AgentIdentityObservation,
        _ rhs: AgentIdentityObservation
    ) -> Bool {
        (lhs.agentKind.rawValue, lhs.externalID, lhs.displayName)
            < (rhs.agentKind.rawValue, rhs.externalID, rhs.displayName)
    }

    private static func processObservationComesBefore(
        _ lhs: ProcessObservation,
        _ rhs: ProcessObservation
    ) -> Bool {
        if lhs.identity.stableKey != rhs.identity.stableKey {
            return lhs.identity.stableKey < rhs.identity.stableKey
        }
        if lhs.resourceID != rhs.resourceID {
            return lhs.resourceID.rawValue < rhs.resourceID.rawValue
        }
        if lhs.parentPID != rhs.parentPID {
            return lhs.parentPID < rhs.parentPID
        }
        if lhs.commandName != rhs.commandName {
            return lhs.commandName < rhs.commandName
        }
        if lhs.cpuPercent.bitPattern != rhs.cpuPercent.bitPattern {
            return lhs.cpuPercent.bitPattern < rhs.cpuPercent.bitPattern
        }
        if lhs.residentBytes != rhs.residentBytes {
            return lhs.residentBytes < rhs.residentBytes
        }
        return (lhs.workingDirectory ?? "") < (rhs.workingDirectory ?? "")
    }

    private static func portObservationComesBefore(
        _ lhs: PortObservation,
        _ rhs: PortObservation
    ) -> Bool {
        (lhs.transport, lhs.localAddress, lhs.port, lhs.ownerProcessID.rawValue)
            < (rhs.transport, rhs.localAddress, rhs.port, rhs.ownerProcessID.rawValue)
    }

    private static func serviceObservationComesBefore(
        _ lhs: ServiceObservation,
        _ rhs: ServiceObservation
    ) -> Bool {
        (lhs.label, lhs.status, lhs.ownerPID ?? -1) < (rhs.label, rhs.status, rhs.ownerPID ?? -1)
    }

    private static func worktreeObservationComesBefore(
        _ lhs: WorktreeObservation,
        _ rhs: WorktreeObservation
    ) -> Bool {
        (lhs.rootPath, lhs.isDirty ? 1 : 0) < (rhs.rootPath, rhs.isDirty ? 1 : 0)
    }

    private static func evidenceComesBefore(
        _ lhs: EvidenceReference,
        _ rhs: EvidenceReference
    ) -> Bool {
        (lhs.source, lhs.key, lhs.observedAt, lhs.confidence.rawValue)
            < (rhs.source, rhs.key, rhs.observedAt, rhs.confidence.rawValue)
    }

    private static func mergedEvidence(
        _ evidence: [EvidenceReference]
    ) -> [EvidenceReference] {
        var byKey: [String: EvidenceReference] = [:]
        for item in evidence {
            let key = "\(item.source)\u{0}\(item.key)"
            guard let existing = byKey[key] else {
                byKey[key] = item
                continue
            }
            if item.confidence > existing.confidence
                || (item.confidence == existing.confidence
                    && item.observedAt > existing.observedAt)
            {
                byKey[key] = item
            }
        }
        return byKey.values.sorted(by: evidenceComesBefore)
    }
}
