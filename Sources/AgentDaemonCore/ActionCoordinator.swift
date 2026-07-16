import ActionPlanner
import CryptoKit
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
        for operation in plan.operations {
            let result = await executor.execute(operation)
            results.append(result)
            if !result.succeeded { break }
        }

        let postActionSnapshot: RuntimeSnapshot
        do {
            postActionSnapshot = try await scanner.scanNow(reason: .postAction)
        } catch {
            let receipt = makeReceipt(
                plan: plan,
                outcome: Self.outcome(results: results, expectedCount: plan.operations.count),
                blockers: [],
                results: results,
                postActionSnapshotID: nil
            )
            _ = try await persistAndPublish(receipt)
            throw Self.failure(.actionFailed, "Post-action observation failed")
        }

        let receipt = makeReceipt(
            plan: plan,
            outcome: Self.outcome(results: results, expectedCount: plan.operations.count),
            blockers: [],
            results: results,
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

    private static func failure(_ code: WireErrorCode, _ message: String) -> WireFailure {
        WireFailure(code: code, message: message, retryable: false)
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
