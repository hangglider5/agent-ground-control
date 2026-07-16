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
    func beginExclusiveScanPause() async -> ScanPauseLease
    func scanWhilePaused(lease: ScanPauseLease, reason: ScanReason) async throws -> RuntimeSnapshot
    func endExclusiveScanPause(_ lease: ScanPauseLease)
    func latestSnapshot() async throws -> RuntimeSnapshot?
    func startPeriodicScan(interval: Duration)
    func stopPeriodicScan()
    func dismissFinding(_ findingID: FindingID) async throws -> RuntimeSnapshot
    func prepareForDataReset() async throws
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

public actor ScanCoordinator {
    private struct InFlight {
        let id: UUID
        let task: Task<RuntimeSnapshot, Error>
    }

    private struct LeaseWaiter {
        let id: UUID
        let continuation: CheckedContinuation<ScanPauseLease, Never>
    }

    private let scanner: any RuntimeScanning
    private let graphBuilder: any GraphBuilding
    private let ruleEvaluator: any RuleEvaluating
    private let store: any GroundControlStoring
    private let clock: any Clock
    private let eventPublisher: @Sendable (WireEvent) async -> Void
    private var inFlight: InFlight?
    private var currentSnapshot: RuntimeSnapshot?
    private var periodicTask: Task<Void, Never>?
    private var periodicGeneration: UUID?
    private var periodicInterval: Duration?
    private var scanPauseLease: ScanPauseLease?
    private var leaseWaiters: [LeaseWaiter] = []
    private var scanPauseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(
        scanner: any RuntimeScanning,
        graphBuilder: any GraphBuilding,
        ruleEvaluator: any RuleEvaluating,
        store: any GroundControlStoring,
        clock: any Clock,
        eventPublisher: @escaping @Sendable (WireEvent) async -> Void
    ) {
        self.scanner = scanner
        self.graphBuilder = graphBuilder
        self.ruleEvaluator = ruleEvaluator
        self.store = store
        self.clock = clock
        self.eventPublisher = eventPublisher
    }

    public func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot {
        while scanPauseLease != nil {
            await waitForExclusiveScanPause()
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        return try await scanWithoutPauseCheck(reason: reason)
    }

    func beginExclusiveScanPause() async -> ScanPauseLease {
        if scanPauseLease != nil {
            return await withCheckedContinuation { continuation in
                leaseWaiters.append(LeaseWaiter(id: UUID(), continuation: continuation))
            }
        }
        let lease = ScanPauseLease(
            periodicInterval: periodicTask == nil ? nil : periodicInterval
        )
        scanPauseLease = lease
        stopPeriodicScan()
        while let running = inFlight {
            _ = try? await awaitAndFinish(running)
        }
        return lease
    }

    func scanWhilePaused(
        lease: ScanPauseLease,
        reason: ScanReason
    ) async throws -> RuntimeSnapshot {
        guard scanPauseLease == lease else { throw ScanCoordinatorError.invalidPauseLease }
        try Task.checkCancellation()
        return try await scanWithoutPauseCheck(reason: reason)
    }

    func endExclusiveScanPause(_ lease: ScanPauseLease) {
        guard scanPauseLease == lease else { return }
        if !leaseWaiters.isEmpty {
            let waiter = leaseWaiters.removeFirst()
            let nextLease = ScanPauseLease(periodicInterval: lease.periodicInterval)
            scanPauseLease = nextLease
            waiter.continuation.resume(returning: nextLease)
            return
        }
        scanPauseLease = nil
        if let interval = lease.periodicInterval { startPeriodicScan(interval: interval) }
        let waiters = Array(scanPauseWaiters.values)
        scanPauseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func exclusiveScanPauseWaiterCount() -> Int {
        leaseWaiters.count + scanPauseWaiters.count
    }

    func exclusiveLeaseWaiterCount() -> Int { leaseWaiters.count }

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
        let graphBuilder = self.graphBuilder
        let ruleEvaluator = self.ruleEvaluator
        let store = self.store
        let task = Task<RuntimeSnapshot, Error> {
            let previous = try await store.latestSnapshot()
            let batch = await scanner.scan()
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
                capabilityErrors: batch.capabilityErrors
            )
            try await store.saveSnapshot(snapshot)
            return snapshot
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
        let findings = previous.findings.map { finding -> Finding in
            guard finding.id == findingID else { return finding }
            var dismissed = finding
            dismissed.dismissed = true
            return dismissed
        }
        let snapshot = try Self.canonicalSnapshot(
            observedAt: clock.now,
            runs: previous.runs,
            resources: previous.resources,
            edges: previous.edges,
            findings: findings,
            capabilityErrors: previous.capabilityErrors
        )
        try await store.saveSnapshot(snapshot)
        currentSnapshot = snapshot
        await eventPublisher(.snapshotChanged(snapshot.id))
        return snapshot
    }

    public func prepareForDataReset() async throws {
        while let running = inFlight {
            _ = try await awaitAndFinish(running)
        }
        currentSnapshot = nil
    }

    public func startPeriodicScan(interval: Duration = .seconds(2)) {
        guard periodicTask == nil else { return }
        periodicInterval = interval
        let generation = UUID()
        periodicGeneration = generation
        let clock = self.clock
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await clock.sleep(for: interval)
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

    private func isCurrentPeriodicGeneration(_ generation: UUID) -> Bool {
        periodicGeneration == generation
    }

    private func awaitAndFinish(_ running: InFlight) async throws -> RuntimeSnapshot {
        do {
            let snapshot = try await running.task.value
            if inFlight?.id == running.id {
                inFlight = nil
                currentSnapshot = snapshot
                await eventPublisher(.snapshotChanged(snapshot.id))
            }
            return snapshot
        } catch {
            if inFlight?.id == running.id { inFlight = nil }
            throw error
        }
    }

    private static func canonicalSnapshot(
        observedAt: Date,
        runs: [AgentRun],
        resources: [Resource],
        edges: [OwnershipEdge],
        findings: [Finding],
        capabilityErrors: [CapabilityError]
    ) throws -> RuntimeSnapshot {
        let provisional = RuntimeSnapshot(
            id: SnapshotID("snapshot:pending"),
            observedAt: observedAt,
            runs: runs,
            resources: resources,
            edges: edges,
            findings: findings,
            capabilityErrors: capabilityErrors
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
            capabilityErrors: capabilityErrors
        )
    }
}

extension ScanCoordinator: DaemonScanning {}

enum ScanCoordinatorError: Error { case findingNotFound, invalidPauseLease }
