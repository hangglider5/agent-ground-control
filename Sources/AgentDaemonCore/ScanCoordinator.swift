import AgentAdapters
import CryptoKit
import Foundation
import GroundControlModel
import OwnershipGraph
import Persistence
import RuleEngine
import RuntimeObserver
import SystemSupport

public enum ScanReason: String, Codable, Sendable {
    case periodic, manual, preview, confirmation, postAction, adapterEvent
}

protocol DaemonScanning: Actor {
    func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot
    func beginExclusiveScanPause() async throws -> ScanPauseLease
    func scanWhilePaused(lease: ScanPauseLease, reason: ScanReason) async throws -> RuntimeSnapshot
    func endExclusiveScanPause(_ lease: ScanPauseLease) async
    func latestSnapshot() async throws -> RuntimeSnapshot?
    func startPeriodicScan(interval: Duration)
    func stopPeriodicScan()
    func dismissFinding(_ findingID: FindingID) async throws -> RuntimeSnapshot
    func prepareForDataReset() async throws
    func installEmptySnapshotAfterDataReset() async throws -> RuntimeSnapshot
}

struct ScanPauseLease: Equatable, Sendable {
    fileprivate let id: UUID
    fileprivate let periodicInterval: Duration?

    init(resumesPeriodicScanning: Bool) {
        id = UUID()
        periodicInterval = resumesPeriodicScanning ? .seconds(2) : nil
    }

    fileprivate init(periodicInterval: Duration?) {
        id = UUID()
        self.periodicInterval = periodicInterval
    }
}

struct ScanLeaseTestHooks: Sendable {
    var beforeEnqueue: @Sendable (UUID) async -> Void = { _ in }
    var beforeGrantResume: @Sendable (UUID) async -> Void = { _ in }
    var afterGrantResume: @Sendable (UUID) async -> Void = { _ in }
    var onCancel: @Sendable (UUID) async -> Void = { _ in }
}

struct ScanLeaseDebugState: Equatable, Sendable {
    let pendingCount: Int
    let queuedCount: Int
    let activeUndeliveredCount: Int
    let cancelledBeforeEnqueueCount: Int
}

private final class LeaseCancellationFlag: @unchecked Sendable {
    private enum State { case pending, cancelled, delivered }
    private let lock = NSLock()
    private var state = State.pending

    func cancel() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .cancelled
            return true
        }
    }

    func markDelivered() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .delivered
            return true
        }
    }

    var isCancelled: Bool { lock.withLock { state == .cancelled } }
}

public actor ScanCoordinator {
    private struct InFlight {
        let id: UUID
        let task: Task<ScanOutcome, Error>
    }

    private struct ScanOutcome {
        let snapshot: RuntimeSnapshot
        let materialSnapshot: RuntimeSnapshot
        let persistence: PersistenceOutcome
    }

    private enum PersistenceOutcome {
        case snapshotSaved(retentionAppliedAt: Date)
        case retentionOnly(appliedAt: Date)
        case skipped

        var retentionAppliedAt: Date? {
            switch self {
            case .snapshotSaved(let appliedAt), .retentionOnly(let appliedAt):
                appliedAt
            case .skipped:
                nil
            }
        }
    }

    private struct LeaseWaiter {
        let id: UUID
        let cancellation: LeaseCancellationFlag
        let continuation: CheckedContinuation<ScanPauseLease, Error>
    }

    private struct ActiveLeaseAcquisition {
        enum Phase { case granting, resumed }
        let request: LeaseWaiter
        let lease: ScanPauseLease
        var phase: Phase
    }

    private let scanner: any RuntimeScanning
    private let adapterCoordinator: (any AdapterCoordinating)?
    private let graphBuilder: any GraphBuilding
    private let ruleEvaluator: any RuleEvaluating
    private let store: any GroundControlStoring
    private let clock: any Clock
    private let eventPublisher: @Sendable (WireEvent) async -> Void
    private let leaseTestHooks: ScanLeaseTestHooks
    private let logger: RedactingLogger
    private var inFlight: InFlight?
    private var currentSnapshot: RuntimeSnapshot?
    private var periodicMaterialSnapshot: RuntimeSnapshot?
    private var periodicMaterialIsStable = false
    private var lastRetentionAppliedAt: Date?
    private var periodicTask: Task<Void, Never>?
    private var periodicGeneration: UUID?
    private var periodicInterval: Duration?
    private var scanPauseLease: ScanPauseLease?
    private var leaseWaiters: [LeaseWaiter] = []
    private var activeLeaseAcquisition: ActiveLeaseAcquisition?
    private var pendingLeaseRequestIDs: Set<UUID> = []
    private var cancelledBeforeLeaseEnqueue: Set<UUID> = []
    private var scanPauseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(
        scanner: any RuntimeScanning,
        adapterCoordinator: (any AdapterCoordinating)? = nil,
        graphBuilder: any GraphBuilding,
        ruleEvaluator: any RuleEvaluating,
        store: any GroundControlStoring,
        clock: any Clock,
        eventPublisher: @escaping @Sendable (WireEvent) async -> Void,
        leaseTestHooks: ScanLeaseTestHooks = ScanLeaseTestHooks(),
        logger: RedactingLogger = RedactingLogger(category: "scan")
    ) {
        self.scanner = scanner
        self.adapterCoordinator = adapterCoordinator
        self.graphBuilder = graphBuilder
        self.ruleEvaluator = ruleEvaluator
        self.store = store
        self.clock = clock
        self.eventPublisher = eventPublisher
        self.leaseTestHooks = leaseTestHooks
        self.logger = logger
    }

    public func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot {
        while scanPauseLease != nil {
            await waitForExclusiveScanPause()
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        return try await scanWithoutPauseCheck(reason: reason)
    }

    func beginExclusiveScanPause() async throws -> ScanPauseLease {
        let id = UUID()
        let cancellation = LeaseCancellationFlag()
        pendingLeaseRequestIDs.insert(id)
        return try await withTaskCancellationHandler {
            let lease = try await withCheckedThrowingContinuation { continuation in
                let request = LeaseWaiter(
                    id: id,
                    cancellation: cancellation,
                    continuation: continuation
                )
                Task { await self.enqueueLeaseRequestAfterHook(request) }
            }
            await leaseTestHooks.afterGrantResume(id)
            guard cancellation.markDelivered() else {
                await cancelLeaseRequest(id: id)
                throw CancellationError()
            }
            guard activeLeaseAcquisition?.request.id == id,
                activeLeaseAcquisition?.lease == lease
            else {
                throw CancellationError()
            }
            activeLeaseAcquisition = nil
            return lease
        } onCancel: {
            guard cancellation.cancel() else { return }
            Task { await self.cancelLeaseRequestAfterHook(id: id) }
        }
    }

    func scanWhilePaused(
        lease: ScanPauseLease,
        reason: ScanReason
    ) async throws -> RuntimeSnapshot {
        guard scanPauseLease == lease else { throw ScanCoordinatorError.invalidPauseLease }
        try Task.checkCancellation()
        return try await scanWithoutPauseCheck(reason: reason)
    }

    func endExclusiveScanPause(_ lease: ScanPauseLease) async {
        guard scanPauseLease == lease else { return }
        await handoffOrReleaseScanPause(periodicInterval: lease.periodicInterval)
    }

    func exclusiveScanPauseWaiterCount() -> Int {
        leaseWaiters.count + scanPauseWaiters.count
    }

    func exclusiveLeaseWaiterCount() -> Int { leaseWaiters.count }

    func exclusiveScanLeaseDebugState() -> ScanLeaseDebugState {
        ScanLeaseDebugState(
            pendingCount: pendingLeaseRequestIDs.count,
            queuedCount: leaseWaiters.count,
            activeUndeliveredCount: activeLeaseAcquisition == nil ? 0 : 1,
            cancelledBeforeEnqueueCount: cancelledBeforeLeaseEnqueue.count
        )
    }

    func hasExclusiveScanPause() -> Bool { scanPauseLease != nil }

    func hasPeriodicScanTask() -> Bool { periodicTask != nil }

    private func waitForExclusiveScanPause() async {
        guard scanPauseLease != nil else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || scanPauseLease == nil {
                    continuation.resume()
                } else {
                    scanPauseWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelScanPauseWaiter(id) }
        }
    }

    private func cancelScanPauseWaiter(_ id: UUID) {
        scanPauseWaiters.removeValue(forKey: id)?.resume()
    }

    private func enqueueLeaseRequestAfterHook(_ request: LeaseWaiter) async {
        await leaseTestHooks.beforeEnqueue(request.id)
        await enqueueLeaseRequest(request)
    }

    private func enqueueLeaseRequest(_ request: LeaseWaiter) async {
        pendingLeaseRequestIDs.remove(request.id)
        let cancelledBeforeEnqueue = cancelledBeforeLeaseEnqueue.remove(request.id) != nil
        if request.cancellation.isCancelled || cancelledBeforeEnqueue {
            request.continuation.resume(throwing: CancellationError())
            return
        }
        guard scanPauseLease == nil else {
            leaseWaiters.append(request)
            return
        }
        let lease = ScanPauseLease(
            periodicInterval: periodicTask == nil ? nil : periodicInterval
        )
        scanPauseLease = lease
        activeLeaseAcquisition = ActiveLeaseAcquisition(
            request: request,
            lease: lease,
            phase: .granting
        )
        stopPeriodicScan()
        while let running = inFlight {
            _ = try? await awaitAndFinish(running)
        }
        await resumeGrantedLeaseIfCurrent(requestID: request.id)
    }

    private func resumeGrantedLeaseIfCurrent(requestID: UUID) async {
        await leaseTestHooks.beforeGrantResume(requestID)
        guard var active = activeLeaseAcquisition,
            active.request.id == requestID,
            active.phase == .granting
        else { return }
        active.phase = .resumed
        activeLeaseAcquisition = active
        active.request.continuation.resume(returning: active.lease)
    }

    private func cancelLeaseRequestAfterHook(id: UUID) async {
        await leaseTestHooks.onCancel(id)
        await cancelLeaseRequest(id: id)
    }

    private func cancelLeaseRequest(id: UUID) async {
        if pendingLeaseRequestIDs.contains(id) {
            cancelledBeforeLeaseEnqueue.insert(id)
            return
        }
        if let index = leaseWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = leaseWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        guard let active = activeLeaseAcquisition, active.request.id == id else { return }
        activeLeaseAcquisition = nil
        if active.phase == .granting {
            active.request.continuation.resume(throwing: CancellationError())
        }
        await handoffOrReleaseScanPause(periodicInterval: active.lease.periodicInterval)
    }

    private func handoffOrReleaseScanPause(periodicInterval: Duration?) async {
        if !leaseWaiters.isEmpty {
            let request = leaseWaiters.removeFirst()
            let nextLease = ScanPauseLease(periodicInterval: periodicInterval)
            scanPauseLease = nextLease
            activeLeaseAcquisition = ActiveLeaseAcquisition(
                request: request,
                lease: nextLease,
                phase: .granting
            )
            await resumeGrantedLeaseIfCurrent(requestID: request.id)
            return
        }
        scanPauseLease = nil
        activeLeaseAcquisition = nil
        if let periodicInterval { startPeriodicScan(interval: periodicInterval) }
        let waiters = Array(scanPauseWaiters.values)
        scanPauseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func scanWithoutPauseCheck(reason: ScanReason) async throws -> RuntimeSnapshot {
        if reason == .periodic, let running = inFlight {
            return try await awaitAndFinish(running)
        }

        while let running = inFlight {
            do {
                _ = try await awaitAndFinish(running)
            } catch {
                // Explicit scans still run fresh after a failed overlapping scan.
            }
        }

        let id = UUID()
        let scanner = self.scanner
        let adapterCoordinator = self.adapterCoordinator
        let graphBuilder = self.graphBuilder
        let ruleEvaluator = self.ruleEvaluator
        let store = self.store
        let clock = self.clock
        let logger = self.logger
        let currentSnapshot = self.currentSnapshot
        let periodicMaterialBaseline = self.periodicMaterialSnapshot
        let lastRetentionAppliedAt = self.lastRetentionAppliedAt
        let task = Task<ScanOutcome, Error> {
            logger.info("scan_started")
            do {
                let previous =
                    if let currentSnapshot {
                        currentSnapshot
                    } else {
                        try await store.latestSnapshot()
                    }
                let baseBatch = await scanner.scan()
                let adapterResults =
                    await adapterCoordinator?.probeAll(
                        context: AdapterProbeContext(
                            baseObservations: baseBatch,
                            observedAt: baseBatch.observedAt
                        )) ?? []
                let adapterIdentities = adapterResults.flatMap { result in
                    result.identities.filter { $0.agentKind == result.adapter }
                }
                let adapterErrors = adapterResults.compactMap(Self.capabilityError)
                let adapterMetadata = adapterResults.map {
                    AdapterSnapshotMetadata(
                        kind: $0.adapter,
                        capability: $0.capability,
                        detectedVersion: $0.detectedVersion
                    )
                }
                let batch = ObservationBatch(
                    observedAt: baseBatch.observedAt,
                    processes: baseBatch.processes,
                    ports: baseBatch.ports,
                    services: baseBatch.services,
                    worktrees: baseBatch.worktrees,
                    identities: baseBatch.identities + adapterIdentities,
                    capabilityErrors: baseBatch.capabilityErrors + adapterErrors
                )
                let previousGraph = previous.map {
                    ResourceOwnershipGraph(runs: $0.runs, resources: $0.resources, edges: $0.edges)
                }
                let graph = try graphBuilder.build(batch: batch, previous: previousGraph)
                let evaluation = ruleEvaluator.evaluate(
                    graph: graph,
                    previousFindings: previous?.findings ?? [],
                    now: batch.observedAt
                )
                let findingsByRun = Dictionary(
                    grouping: evaluation.findings.flatMap { finding in
                        finding.runIDs.map { ($0, finding.id) }
                    }, by: \.0
                ).mapValues { values in values.map(\.1) }
                let runs = graph.runs.map { run in
                    AgentRun(
                        id: run.id,
                        agentKind: run.agentKind,
                        externalID: run.externalID,
                        displayName: run.displayName,
                        lifecycle: run.lifecycle,
                        state: evaluation.runStates[run.id] ?? .unknown,
                        startedAt: run.startedAt,
                        lastObservedAt: run.lastObservedAt,
                        workingDirectory: run.workingDirectory,
                        resourceIDs: run.resourceIDs,
                        findingIDs: findingsByRun[run.id] ?? [],
                        capability: run.capability
                    )
                }
                let snapshot = try Self.canonicalSnapshot(
                    observedAt: batch.observedAt,
                    runs: runs,
                    resources: graph.resources,
                    edges: graph.edges,
                    findings: evaluation.findings,
                    capabilityErrors: batch.capabilityErrors,
                    adapterMetadata: adapterMetadata
                )
                let materialSnapshot = Self.periodicMaterialSnapshot(snapshot)
                let persistence = try await Self.persistScanResult(
                    snapshot,
                    materialSnapshot: materialSnapshot,
                    reason: reason,
                    periodicMaterialBaseline: periodicMaterialBaseline,
                    lastRetentionAppliedAt: lastRetentionAppliedAt,
                    store: store,
                    clock: clock
                )
                logger.info("scan_completed")
                return ScanOutcome(
                    snapshot: snapshot,
                    materialSnapshot: materialSnapshot,
                    persistence: persistence
                )
            } catch {
                logger.error("scan_failed")
                throw error
            }
        }
        let running = InFlight(id: id, task: task)
        inFlight = running
        return try await awaitAndFinish(running)
    }

    public func latestSnapshot() async throws -> RuntimeSnapshot? { currentSnapshot }

    public func dismissFinding(_ findingID: FindingID) async throws -> RuntimeSnapshot {
        while let running = inFlight {
            _ = try await awaitAndFinish(running)
        }
        let previous =
            if let currentSnapshot {
                currentSnapshot
            } else {
                try await store.latestSnapshot()
            }
        guard let previous,
            previous.findings.contains(where: { $0.id == findingID })
        else {
            throw ScanCoordinatorError.findingNotFound
        }
        let now = clock.now
        let findings = previous.findings.map { finding -> Finding in
            guard finding.id == findingID else { return finding }
            var dismissed = finding
            dismissed.dismissed = true
            return dismissed
        }
        let snapshot = try Self.canonicalSnapshot(
            observedAt: now,
            runs: previous.runs,
            resources: previous.resources,
            edges: previous.edges,
            findings: findings,
            capabilityErrors: previous.capabilityErrors,
            adapterMetadata: previous.adapterMetadata
        )
        lastRetentionAppliedAt = try await Self.persistSnapshot(snapshot, to: store)
        currentSnapshot = snapshot
        updatePeriodicMaterialState(snapshot)
        await eventPublisher(.snapshotChanged(snapshot.id))
        return snapshot
    }

    public func prepareForDataReset() async throws {
        while let running = inFlight {
            _ = try await awaitAndFinish(running)
        }
        currentSnapshot = nil
        periodicMaterialSnapshot = nil
        periodicMaterialIsStable = false
        lastRetentionAppliedAt = nil
    }

    public func installEmptySnapshotAfterDataReset() async throws -> RuntimeSnapshot {
        let now = clock.now
        let snapshot = try Self.canonicalSnapshot(
            observedAt: now,
            runs: [],
            resources: [],
            edges: [],
            findings: [],
            capabilityErrors: [],
            adapterMetadata: []
        )
        lastRetentionAppliedAt = try await Self.persistSnapshot(snapshot, to: store)
        currentSnapshot = snapshot
        updatePeriodicMaterialState(snapshot)
        await eventPublisher(.snapshotChanged(snapshot.id))
        return snapshot
    }

    public func startPeriodicScan(interval: Duration = .seconds(2)) {
        guard periodicTask == nil else { return }
        periodicInterval = interval
        let generation = UUID()
        periodicGeneration = generation
        let clock = self.clock
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.periodicDelay(baseInterval: interval) else {
                    return
                }
                do {
                    try await clock.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, await self.isCurrentPeriodicGeneration(generation) else { return }
                _ = try? await self.scanNow(reason: .periodic)
            }
        }
    }

    public func stopPeriodicScan() {
        periodicGeneration = nil
        periodicTask?.cancel()
        periodicTask = nil
        periodicInterval = nil
    }

    private func periodicDelay(baseInterval: Duration) -> Duration {
        guard baseInterval == .seconds(2), periodicMaterialIsStable else {
            return baseInterval
        }
        return .seconds(4)
    }

    private func isCurrentPeriodicGeneration(_ generation: UUID) -> Bool {
        periodicGeneration == generation
    }

    private func awaitAndFinish(_ running: InFlight) async throws -> RuntimeSnapshot {
        do {
            let outcome = try await running.task.value
            if inFlight?.id == running.id {
                inFlight = nil
                currentSnapshot = outcome.snapshot
                if let appliedAt = outcome.persistence.retentionAppliedAt {
                    lastRetentionAppliedAt = appliedAt
                }
                updatePeriodicMaterialState(materialSnapshot: outcome.materialSnapshot)
                await eventPublisher(.snapshotChanged(outcome.snapshot.id))
            }
            return outcome.snapshot
        } catch {
            if inFlight?.id == running.id { inFlight = nil }
            throw error
        }
    }

    private func updatePeriodicMaterialState(_ snapshot: RuntimeSnapshot) {
        updatePeriodicMaterialState(
            materialSnapshot: Self.periodicMaterialSnapshot(snapshot)
        )
    }

    private func updatePeriodicMaterialState(materialSnapshot: RuntimeSnapshot) {
        periodicMaterialIsStable = periodicMaterialSnapshot == materialSnapshot
        periodicMaterialSnapshot = materialSnapshot
    }

    static func periodicMaterialSnapshot(_ snapshot: RuntimeSnapshot) -> RuntimeSnapshot {
        let heartbeat = Date(timeIntervalSince1970: 0)
        let runs = snapshot.runs.map { run in
            AgentRun(
                id: run.id,
                agentKind: run.agentKind,
                externalID: run.externalID,
                displayName: run.displayName,
                lifecycle: run.lifecycle,
                state: run.state,
                startedAt: run.startedAt,
                lastObservedAt: heartbeat,
                workingDirectory: run.workingDirectory,
                resourceIDs: run.resourceIDs,
                findingIDs: run.findingIDs,
                capability: run.capability
            )
        }
        let resources = snapshot.resources.map { resource -> Resource in
            guard case .process(let process) = resource else { return resource }
            return .process(
                ProcessResource(
                    id: process.id,
                    identity: process.identity,
                    parentPID: process.parentPID,
                    commandName: process.commandName,
                    cpuPercent: 0,
                    residentBytes: 0,
                    workingDirectory: process.workingDirectory
                ))
        }
        let edges = snapshot.edges.map { edge in
            OwnershipEdge(
                runID: edge.runID,
                resourceID: edge.resourceID,
                kind: edge.kind,
                confidence: edge.confidence,
                evidence: normalizedPeriodicEvidence(edge.evidence, heartbeat: heartbeat)
            )
        }
        let findings = snapshot.findings.map { finding in
            Finding(
                id: finding.id,
                kind: finding.kind,
                severity: finding.severity,
                actionability: finding.actionability,
                runIDs: finding.runIDs,
                resourceIDs: finding.resourceIDs,
                ruleVersion: finding.ruleVersion,
                evidence: normalizedPeriodicEvidence(finding.evidence, heartbeat: heartbeat),
                firstObservedAt: heartbeat,
                lastObservedAt: heartbeat,
                dismissed: finding.dismissed
            )
        }
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:periodic-material"),
            observedAt: heartbeat,
            runs: runs,
            resources: resources,
            edges: edges,
            findings: findings,
            capabilityErrors: snapshot.capabilityErrors,
            adapterMetadata: snapshot.adapterMetadata
        )
    }

    private static func normalizedPeriodicEvidence(
        _ evidence: [EvidenceReference],
        heartbeat: Date
    ) -> [EvidenceReference] {
        evidence.map {
            EvidenceReference(
                source: $0.source,
                key: $0.key,
                confidence: $0.confidence,
                observedAt: heartbeat
            )
        }
    }

    private static func canonicalSnapshot(
        observedAt: Date,
        runs: [AgentRun],
        resources: [Resource],
        edges: [OwnershipEdge],
        findings: [Finding],
        capabilityErrors: [CapabilityError],
        adapterMetadata: [AdapterSnapshotMetadata] = []
    ) throws -> RuntimeSnapshot {
        let provisional = RuntimeSnapshot(
            id: SnapshotID("snapshot:pending"),
            observedAt: observedAt,
            runs: runs,
            resources: resources,
            edges: edges,
            findings: findings,
            capabilityErrors: capabilityErrors,
            adapterMetadata: adapterMetadata
        )
        let data = try JSONEncoder.groundControl.encode(provisional)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:\(digest)"),
            observedAt: observedAt,
            runs: runs,
            resources: resources,
            edges: edges,
            findings: findings,
            capabilityErrors: capabilityErrors,
            adapterMetadata: adapterMetadata
        )
    }

    private static func persistSnapshot(
        _ snapshot: RuntimeSnapshot,
        to store: any GroundControlStoring
    ) async throws -> Date {
        try await store.saveSnapshotApplyingRetention(snapshot)
    }

    private static let retentionInterval: TimeInterval = 60 * 60

    private static func persistScanResult(
        _ snapshot: RuntimeSnapshot,
        materialSnapshot: RuntimeSnapshot,
        reason: ScanReason,
        periodicMaterialBaseline: RuntimeSnapshot?,
        lastRetentionAppliedAt: Date?,
        store: any GroundControlStoring,
        clock: any Clock
    ) async throws -> PersistenceOutcome {
        let isStablePeriodic =
            reason == .periodic && periodicMaterialBaseline == materialSnapshot
        guard isStablePeriodic else {
            let appliedAt = try await persistSnapshot(snapshot, to: store)
            return .snapshotSaved(retentionAppliedAt: appliedAt)
        }

        let now = clock.now
        let retentionIsDue =
            lastRetentionAppliedAt.map {
                let elapsed = now.timeIntervalSince($0)
                return elapsed < 0 || elapsed >= retentionInterval
            } ?? true
        guard retentionIsDue else { return .skipped }

        let appliedAt = try await store.applyRetention()
        return .retentionOnly(appliedAt: appliedAt)
    }

    private static func capabilityError(_ result: AdapterProbeResult) -> CapabilityError? {
        let reason: String
        switch result.capability {
        case .available:
            return nil
        case .degraded(let value), .unavailable(let value):
            reason = value
        }
        return CapabilityError(
            capability: "adapter.\(result.adapter.rawValue)",
            code: reason,
            message: "\(result.adapter.rawValue) adapter unavailable"
        )
    }
}

extension ScanCoordinator: DaemonScanning {}

enum ScanCoordinatorError: Error { case findingNotFound, invalidPauseLease }
