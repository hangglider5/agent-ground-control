import ActionPlanner
import CryptoKit
import Darwin
import Foundation
import GroundControlModel
import NativeExecutor
import Persistence
import SystemSupport

protocol ActionSnapshotScanning: Actor {
    func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot
}

extension ScanCoordinator: ActionSnapshotScanning {}

protocol ActionTokenVaulting: Actor {
    func issue(planID: ActionPlanID, expiresAt: Date) -> String
    func consume(token: String, planID: ActionPlanID, now: Date) -> Bool
    func invalidateAll()
}

extension ConfirmationVault: ActionTokenVaulting {}

actor ActionCoordinator {
    private let scanner: any ActionSnapshotScanning
    private let planner: any ActionPlanning
    private let validator: any ActionValidating
    private let tokenVault: any ActionTokenVaulting
    private let executor: any OperationExecuting
    private let store: any GroundControlStoring
    private let clock: any Clock
    private let eventPublisher: @Sendable (WireEvent) async -> Void
    private let transactionGate = ConfirmationGate()
    private var pendingPlans: [FindingID: ActionPlan] = [:]

    init(
        scanner: any ActionSnapshotScanning,
        planner: any ActionPlanning,
        validator: any ActionValidating,
        tokenVault: any ActionTokenVaulting,
        executor: any OperationExecuting,
        store: any GroundControlStoring,
        clock: any Clock,
        eventPublisher: @escaping @Sendable (WireEvent) async -> Void
    ) {
        self.scanner = scanner
        self.planner = planner
        self.validator = validator
        self.tokenVault = tokenVault
        self.executor = executor
        self.store = store
        self.clock = clock
        self.eventPublisher = eventPublisher
    }

    func preview(findingID: FindingID) async throws -> PlanEnvelope {
        let lease = try await transactionGate.acquire()
        do {
            try Task.checkCancellation()
            let preview = try await performPreview(findingID: findingID)
            await transactionGate.release(lease)
            return preview
        } catch {
            await transactionGate.release(lease)
            throw error
        }
    }

    private func performPreview(findingID: FindingID) async throws -> PlanEnvelope {
        let snapshot = try await scanner.scanNow(reason: .preview)
        let planned = await planner.plan(findingID: findingID, snapshot: snapshot)
        let reduced = PlanEnvelope(plan: planned.plan, confirmationToken: nil)
        try await store.savePlanMetadata(reduced)

        guard planned.plan.blockers.isEmpty else {
            pendingPlans.removeValue(forKey: findingID)
            return reduced
        }
        let token = await tokenVault.issue(
            planID: planned.plan.id,
            expiresAt: planned.plan.expiresAt
        )
        pendingPlans[findingID] = planned.plan
        return PlanEnvelope(plan: planned.plan, confirmationToken: token)
    }

    func confirm(findingID: FindingID, token: String) async throws -> ActionReceipt {
        let lease = try await transactionGate.acquire()
        do {
            try Task.checkCancellation()
            let receipt = try await performConfirmation(findingID: findingID, token: token)
            await transactionGate.release(lease)
            return receipt
        } catch {
            await transactionGate.release(lease)
            throw error
        }
    }

    func beginDataReset() async throws -> ActionTransactionLease {
        let lease = try await transactionGate.acquire()
        pendingPlans.removeAll()
        await tokenVault.invalidateAll()
        return lease
    }

    func endDataReset(_ lease: ActionTransactionLease) async {
        await transactionGate.release(lease)
    }

    func transactionGateDebugState() async -> ConfirmationGateDebugState {
        await transactionGate.debugState()
    }

    private func performConfirmation(findingID: FindingID, token: String) async throws
        -> ActionReceipt
    {
        guard let plan = pendingPlans[findingID] else {
            throw Self.failure(.staleConfirmation, "No pending cleanup preview")
        }
        guard await tokenVault.consume(token: token, planID: plan.id, now: clock.now) else {
            throw Self.failure(.staleConfirmation, "Confirmation is invalid or expired")
        }
        pendingPlans.removeValue(forKey: findingID)

        let confirmationSnapshot = try await scanner.scanNow(reason: .confirmation)
        let blockers = validator.revalidate(
            plan: plan,
            against: confirmationSnapshot,
            now: clock.now
        )
        guard blockers.isEmpty else {
            let receipt = makeReceipt(
                plan: plan,
                outcome: .blocked,
                blockers: blockers,
                results: [],
                postActionSnapshotID: nil
            )
            _ = try await persistAndPublish(receipt)
            throw Self.failure(.planBlocked, "Cleanup preconditions changed")
        }

        var results: [OperationResult] = []
        for (index, operation) in plan.operations.enumerated() {
            let result = await executor.execute(operation)
            results.append(result)
            if !result.succeeded {
                results.append(
                    contentsOf: plan.operations.dropFirst(index + 1).map {
                        OperationResult(
                            operation: $0,
                            status: .skipped,
                            errorCode: "prior_operation_failed"
                        )
                    }
                )
                break
            }
        }

        let postActionSnapshot: RuntimeSnapshot
        do {
            postActionSnapshot = try await scanner.scanNow(reason: .postAction)
        } catch {
            let failedResults = Self.observationFailedResults(results)
            let receipt = makeReceipt(
                plan: plan,
                outcome: Self.outcome(
                    results: failedResults,
                    expectedCount: plan.operations.count
                ),
                blockers: [],
                results: failedResults,
                postActionSnapshotID: nil
            )
            _ = try await persistAndPublish(receipt)
            throw Self.failure(.actionFailed, "Post-action observation failed")
        }

        let verifiedResults = Self.postconditionResults(
            results,
            snapshot: postActionSnapshot
        )
        let receipt = makeReceipt(
            plan: plan,
            outcome: Self.outcome(
                results: verifiedResults,
                expectedCount: plan.operations.count
            ),
            blockers: [],
            results: verifiedResults,
            postActionSnapshotID: postActionSnapshot.id
        )
        return try await persistAndPublish(receipt)
    }

    private func makeReceipt(
        plan: ActionPlan,
        outcome: ActionOutcome,
        blockers: [PlanBlocker],
        results: [OperationResult],
        postActionSnapshotID: SnapshotID?
    ) -> ActionReceipt {
        let createdAt = clock.now
        let material = ReceiptIdentityMaterial(
            planID: plan.id,
            createdAt: createdAt,
            outcome: outcome,
            blockers: blockers,
            results: results,
            postActionSnapshotID: postActionSnapshotID
        )
        let data = (try? JSONEncoder.groundControl.encode(material)) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ActionReceipt(
            id: ActionReceiptID("receipt:\(digest)"),
            planID: plan.id,
            findingID: plan.findingID,
            createdAt: createdAt,
            outcome: outcome,
            preconditionResults: blockers,
            operationResults: results,
            postActionSnapshotID: postActionSnapshotID
        )
    }

    private func persistAndPublish(_ receipt: ActionReceipt) async throws -> ActionReceipt {
        let data = try JSONEncoder.groundControl.encode(receipt)
        let canonical = try JSONDecoder.groundControl.decode(ActionReceipt.self, from: data)
        try await store.saveReceipt(canonical)
        await eventPublisher(.receiptCreated(canonical.id))
        return canonical
    }

    private static func outcome(
        results: [OperationResult],
        expectedCount: Int
    ) -> ActionOutcome {
        let succeeded = results.filter(\.succeeded).count
        if succeeded == expectedCount, results.count == expectedCount { return .succeeded }
        if succeeded > 0 { return .partiallySucceeded }
        return .failed
    }

    private static func observationFailedResults(_ results: [OperationResult])
        -> [OperationResult]
    {
        results.map { result in
            guard result.succeeded else { return result }
            return OperationResult(
                operation: result.operation,
                succeeded: false,
                errorCode: "post_action_observation_failed"
            )
        }
    }

    private static func postconditionResults(
        _ results: [OperationResult],
        snapshot: RuntimeSnapshot
    ) -> [OperationResult] {
        results.map { result in
            if result.succeeded,
                let capability = requiredObservationCapability(for: result.operation),
                snapshot.capabilityErrors.contains(where: { $0.capability == capability })
            {
                return OperationResult(
                    operation: result.operation,
                    succeeded: false,
                    errorCode: "post_action_observation_failed"
                )
            }
            guard result.succeeded, postconditionSatisfied(result.operation, snapshot: snapshot)
            else {
                guard result.succeeded else { return result }
                return OperationResult(
                    operation: result.operation,
                    succeeded: false,
                    errorCode: "postcondition_failed"
                )
            }
            return result
        }
    }

    private static func requiredObservationCapability(
        for operation: PlannedOperation
    ) -> String? {
        switch operation {
        case .terminate, .agentControl:
            return "processes"
        case .launchctl:
            return "launchd"
        }
    }

    private static func postconditionSatisfied(
        _ operation: PlannedOperation,
        snapshot: RuntimeSnapshot
    ) -> Bool {
        switch operation {
        case .terminate(let identity):
            return !containsProcess(identity, snapshot: snapshot)
        case .agentControl(let agent, let action, _, let executableIdentity):
            guard agent == .openClaw, let action = AgentControlAction(rawValue: action) else {
                return false
            }
            guard !containsProcess(executableIdentity, snapshot: snapshot) else { return false }
            switch action {
            case .gatewayStop:
                return true
            case .gatewayRestart:
                let canonicalPath = URL(fileURLWithPath: executableIdentity.executablePath)
                    .standardizedFileURL.path
                return snapshot.resources.contains { resource in
                    guard case .process(let process) = resource else { return false }
                    return process.identity != executableIdentity
                        && process.identity.uid == getuid()
                        && URL(fileURLWithPath: process.identity.executablePath)
                            .standardizedFileURL.path == canonicalPath
                }
            }
        case .launchctl(let label, let action):
            let statuses = snapshot.resources.compactMap { resource -> String? in
                guard case .service(let service) = resource, service.label == label else {
                    return nil
                }
                return service.status.lowercased()
            }
            switch LaunchctlAction(rawValue: action) {
            case .bootout:
                return statuses.isEmpty
                    || statuses.allSatisfy {
                        ["inactive", "stopped", "unloaded", "exited"].contains($0)
                    }
            case .kickstart:
                return !statuses.isEmpty
                    && statuses.allSatisfy {
                        ["active", "running", "loaded"].contains($0)
                    }
            case nil:
                return false
            }
        }
    }

    private static func containsProcess(
        _ identity: ProcessIdentity,
        snapshot: RuntimeSnapshot
    ) -> Bool {
        snapshot.resources.contains { resource in
            guard case .process(let process) = resource else { return false }
            return process.identity == identity
        }
    }

    private static func failure(_ code: WireErrorCode, _ message: String) -> WireFailure {
        WireFailure(code: code, message: message, retryable: false)
    }
}

struct ActionTransactionLease: Equatable, Sendable {
    fileprivate let id: UUID
}

struct ConfirmationGateDebugState: Equatable, Sendable {
    let activeHolderCount: Int
    let waiterCount: Int
    let pendingAcquireCount: Int
    let cancelledBeforeEnqueueCount: Int
}

actor ConfirmationGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<ActionTransactionLease, Error>
    }

    private var activeHolderID: UUID?
    private var waiters: [Waiter] = []
    private var pendingAcquireIDs: Set<UUID> = []
    private var cancelledBeforeEnqueue: Set<UUID> = []
    private let onGrant: (@Sendable (UUID) async -> Void)?
    private let onCancel: (@Sendable (UUID) async -> Void)?

    init(
        onGrant: (@Sendable (UUID) async -> Void)? = nil,
        onCancel: (@Sendable (UUID) async -> Void)? = nil
    ) {
        self.onGrant = onGrant
        self.onCancel = onCancel
    }

    func acquire() async throws -> ActionTransactionLease {
        let id = UUID()
        try Task.checkCancellation()
        pendingAcquireIDs.insert(id)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task { await self.enqueue(id: id, continuation: continuation) }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func release(_ lease: ActionTransactionLease) {
        guard activeHolderID == lease.id else { return }
        guard !waiters.isEmpty else {
            activeHolderID = nil
            return
        }
        let next = waiters.removeFirst()
        activeHolderID = next.id
        next.continuation.resume(returning: ActionTransactionLease(id: next.id))
    }

    func debugState() -> ConfirmationGateDebugState {
        ConfirmationGateDebugState(
            activeHolderCount: activeHolderID == nil ? 0 : 1,
            waiterCount: waiters.count,
            pendingAcquireCount: pendingAcquireIDs.count,
            cancelledBeforeEnqueueCount: cancelledBeforeEnqueue.count
        )
    }

    private func enqueue(
        id: UUID,
        continuation: CheckedContinuation<ActionTransactionLease, Error>
    ) async {
        pendingAcquireIDs.remove(id)
        if cancelledBeforeEnqueue.remove(id) != nil {
            continuation.resume(throwing: CancellationError())
        } else if activeHolderID == nil {
            activeHolderID = id
            if let onGrant { await onGrant(id) }
            continuation.resume(returning: ActionTransactionLease(id: id))
        } else {
            waiters.append(Waiter(id: id, continuation: continuation))
        }
    }

    private func cancel(id: UUID) async {
        if let onCancel { await onCancel(id) }
        if activeHolderID == id { return }
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else if pendingAcquireIDs.contains(id) {
            cancelledBeforeEnqueue.insert(id)
        }
    }
}

private struct ReceiptIdentityMaterial: Codable {
    let planID: ActionPlanID
    let createdAt: Date
    let outcome: ActionOutcome
    let blockers: [PlanBlocker]
    let results: [OperationResult]
    let postActionSnapshotID: SnapshotID?
}
