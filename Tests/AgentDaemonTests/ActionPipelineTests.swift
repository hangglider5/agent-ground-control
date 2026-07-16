import ActionPlanner
import Foundation
import GroundControlModel
import NativeExecutor
import OwnershipGraph
import Persistence
import SystemSupport
import XCTest

@testable import AgentDaemonCore

final class ActionPipelineTests: XCTestCase {
    func testPreviewAndConfirmRescanBeforeMutationAndWriteReceipt() async throws {
        let fixture = PipelineFixture(blockers: [])
        let preview = try await fixture.coordinator.preview(findingID: fixture.findingID)
        let token = try XCTUnwrap(preview.confirmationToken)
        let previewScanCount = await fixture.scanner.scanCount
        XCTAssertEqual(previewScanCount, 1)

        let receipt = try await fixture.coordinator.confirm(
            findingID: fixture.findingID,
            token: token
        )

        let finalScanCount = await fixture.scanner.scanCount
        let operations = await fixture.executor.operations
        let events = await fixture.events.values
        let receipts = try await fixture.store.listReceipts(limit: 10)
        XCTAssertEqual(finalScanCount, 3)
        XCTAssertEqual(receipt.outcome, .succeeded)
        XCTAssertEqual(operations, fixture.plan.operations)
        XCTAssertEqual(receipts, [receipt])
        XCTAssertEqual(events, [.receiptCreated(receipt.id)])
    }

    func testDirtyWorktreeAfterPreviewMutatesNothingAndWritesBlockedReceipt() async throws {
        let blocker = PlanBlocker(code: .dirtyWorktree, message: "dirty", evidence: [])
        let fixture = PipelineFixture(blockers: [blocker])
        let preview = try await fixture.coordinator.preview(findingID: fixture.findingID)

        do {
            _ = try await fixture.coordinator.confirm(
                findingID: fixture.findingID,
                token: try XCTUnwrap(preview.confirmationToken)
            )
            XCTFail("confirmation should be blocked")
        } catch let failure as WireFailure {
            XCTAssertEqual(failure.code, .planBlocked)
        }

        let scanCount = await fixture.scanner.scanCount
        let operations = await fixture.executor.operations
        let receipts = try await fixture.store.listReceipts(limit: 1)
        XCTAssertEqual(scanCount, 2)
        XCTAssertEqual(operations, [])
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.outcome, .blocked)
        XCTAssertEqual(receipt.preconditionResults, [blocker])
        XCTAssertNil(receipt.postActionSnapshotID)
    }

    func testSingleUseTokenAndActorSerializationPermitExactlyOneExecution() async throws {
        let fixture = PipelineFixture(blockers: [])
        let preview = try await fixture.coordinator.preview(findingID: fixture.findingID)
        let token = try XCTUnwrap(preview.confirmationToken)

        async let first = captureResult {
            try await fixture.coordinator.confirm(
                findingID: fixture.findingID,
                token: token
            )
        }
        async let second = captureResult {
            try await fixture.coordinator.confirm(
                findingID: fixture.findingID,
                token: token
            )
        }
        let results = await [first, second]

        let successCount = results.reduce(into: 0) { count, result in
            if case .success = result { count += 1 }
        }
        let operationCount = await fixture.executor.operations.count
        XCTAssertEqual(successCount, 1)
        XCTAssertEqual(operationCount, 1)
    }

    func testConfirmationsForDifferentFindingsExecuteInFIFOOrderWithGlobalMutualExclusion()
        async throws
    {
        let now = Date()
        let firstFinding = FindingID("finding:first")
        let secondFinding = FindingID("finding:second")
        let firstPlan = actionPlan(
            id: "plan:first",
            findingID: firstFinding,
            pid: 41,
            now: now
        )
        let secondPlan = actionPlan(
            id: "plan:second",
            findingID: secondFinding,
            pid: 42,
            now: now
        )
        let scanner = RepeatingSnapshotScanner(
            snapshot: snapshot(id: "snapshot:serial", findingID: firstFinding, at: now)
        )
        let executor = GatedConcurrencyExecutor()
        let store = PipelineStore()
        let coordinator = ActionCoordinator(
            scanner: scanner,
            planner: PlanByFindingPlanner(plans: [
                firstFinding: firstPlan,
                secondFinding: secondPlan,
            ]),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: executor,
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let firstPreview = try await coordinator.preview(findingID: firstFinding)
        let secondPreview = try await coordinator.preview(findingID: secondFinding)
        let firstToken = try XCTUnwrap(firstPreview.confirmationToken)
        let secondToken = try XCTUnwrap(secondPreview.confirmationToken)

        let first = Task {
            try await coordinator.confirm(findingID: firstFinding, token: firstToken)
        }
        await executor.waitUntilFirstInvocationStarts()
        let second = Task {
            try await coordinator.confirm(findingID: secondFinding, token: secondToken)
        }
        for _ in 0..<100 { await Task.yield() }
        await executor.releaseFirstInvocation()
        _ = try await first.value
        _ = try await second.value

        let maximumConcurrent = await executor.maximumConcurrent
        let operations = await executor.operations
        XCTAssertEqual(maximumConcurrent, 1)
        XCTAssertEqual(operations, firstPlan.operations + secondPlan.operations)
    }

    func testCancelledFailingConfirmationReleasesGlobalGateForNextConfirmation() async throws {
        let now = Date()
        let firstFinding = FindingID("finding:cancelled")
        let secondFinding = FindingID("finding:after-cancel")
        let firstPlan = actionPlan(
            id: "plan:cancelled",
            findingID: firstFinding,
            pid: 51,
            now: now
        )
        let secondPlan = actionPlan(
            id: "plan:after-cancel",
            findingID: secondFinding,
            pid: 52,
            now: now
        )
        let executor = CancellationAwareExecutor()
        let coordinator = ActionCoordinator(
            scanner: RepeatingSnapshotScanner(
                snapshot: snapshot(id: "snapshot:cancel", findingID: firstFinding, at: now)
            ),
            planner: PlanByFindingPlanner(plans: [
                firstFinding: firstPlan,
                secondFinding: secondPlan,
            ]),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: executor,
            store: PipelineStore(),
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let firstPreview = try await coordinator.preview(findingID: firstFinding)
        let secondPreview = try await coordinator.preview(findingID: secondFinding)
        let firstToken = try XCTUnwrap(firstPreview.confirmationToken)
        let secondToken = try XCTUnwrap(secondPreview.confirmationToken)
        let first = Task {
            try await coordinator.confirm(findingID: firstFinding, token: firstToken)
        }
        await executor.waitUntilFirstInvocationStarts()
        let second = Task {
            try await coordinator.confirm(findingID: secondFinding, token: secondToken)
        }

        first.cancel()
        let firstReceipt = try await first.value
        let secondReceipt = try await second.value
        let maximumConcurrent = await executor.maximumConcurrent
        let invocationCount = await executor.invocationCount

        XCTAssertEqual(firstReceipt.outcome, .failed)
        XCTAssertEqual(secondReceipt.outcome, .succeeded)
        XCTAssertEqual(maximumConcurrent, 1)
        XCTAssertEqual(invocationCount, 2)
    }

    func testExecutorSuccessWithExactTargetIdentityStillObservedProducesFailedReceipt()
        async throws
    {
        let fixture = PipelineFixture(blockers: [])
        let postSnapshot = snapshot(
            id: "snapshot:post-still-running",
            findingID: fixture.findingID,
            at: Date(),
            resources: [processResource(for: fixture.plan.operations[0])]
        )
        await fixture.scanner.replaceLastSnapshot(postSnapshot)
        let preview = try await fixture.coordinator.preview(findingID: fixture.findingID)

        let receipt = try await fixture.coordinator.confirm(
            findingID: fixture.findingID,
            token: try XCTUnwrap(preview.confirmationToken)
        )

        XCTAssertEqual(receipt.outcome, .failed)
        XCTAssertEqual(receipt.operationResults.first?.succeeded, false)
        XCTAssertEqual(receipt.operationResults.first?.errorCode, "postcondition_failed")
        XCTAssertEqual(receipt.postActionSnapshotID, postSnapshot.id)
    }

    func testPostActionScanFailurePersistsFailedReceiptWithObservationErrorEvidence()
        async throws
    {
        let now = Date()
        let findingID = FindingID("finding:post-scan-error")
        let plan = actionPlan(
            id: "plan:post-scan-error",
            findingID: findingID,
            pid: 61,
            now: now
        )
        let store = PipelineStore()
        let coordinator = ActionCoordinator(
            scanner: ThrowingPostActionScanner(
                snapshot: snapshot(id: "snapshot:before-error", findingID: findingID, at: now)
            ),
            planner: FixedPlanner(plan: plan),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: RecordingExecutor(),
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let preview = try await coordinator.preview(findingID: findingID)
        let token = try XCTUnwrap(preview.confirmationToken)

        do {
            _ = try await coordinator.confirm(findingID: findingID, token: token)
            XCTFail("post-action scan failure must be surfaced")
        } catch let failure as WireFailure {
            XCTAssertEqual(failure.code, .actionFailed)
        }

        let receipts = try await store.listReceipts(limit: 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.outcome, .failed)
        XCTAssertNil(receipt.postActionSnapshotID)
        XCTAssertEqual(receipt.operationResults.first?.succeeded, false)
        XCTAssertEqual(
            receipt.operationResults.first?.errorCode,
            "post_action_observation_failed"
        )
    }

    func testGatewayRestartRequiresNewCurrentUIDProcessAtCanonicalExecutablePath()
        async throws
    {
        let now = Date()
        let findingID = FindingID("finding:gateway-restart")
        let oldIdentity = ProcessIdentity(
            uid: UInt32(getuid()),
            pid: 71,
            startedAt: now.addingTimeInterval(-20),
            executablePath: "/opt/openclaw/bin/openclaw"
        )
        let operation = PlannedOperation.agentControl(
            agent: .openClaw,
            action: AgentControlAction.gatewayRestart.rawValue,
            profile: nil,
            executableIdentity: oldIdentity
        )
        let withoutReplacement = try await confirmedReceipt(
            operation: operation,
            findingID: findingID,
            postResources: [],
            now: now
        )
        let replacement = ProcessIdentity(
            uid: UInt32(getuid()),
            pid: 72,
            startedAt: now,
            executablePath: oldIdentity.executablePath
        )
        let withReplacement = try await confirmedReceipt(
            operation: operation,
            findingID: FindingID("finding:gateway-restart-success"),
            postResources: [processResource(identity: replacement, commandName: "openclaw")],
            now: now
        )

        XCTAssertEqual(withoutReplacement.outcome, .failed)
        XCTAssertEqual(
            withoutReplacement.operationResults.first?.errorCode,
            "postcondition_failed"
        )
        XCTAssertEqual(withReplacement.outcome, .succeeded)
    }

    func testLaunchctlPostconditionUsesExplicitStatusAllowlistAndFailsUnknownClosed()
        async throws
    {
        let now = Date()
        let label = "com.example.agent"
        let stopped = try await confirmedReceipt(
            operation: .launchctl(label: label, action: LaunchctlAction.bootout.rawValue),
            findingID: FindingID("finding:bootout-stopped"),
            postResources: [serviceResource(label: label, status: "stopped")],
            now: now
        )
        let unknown = try await confirmedReceipt(
            operation: .launchctl(label: label, action: LaunchctlAction.bootout.rawValue),
            findingID: FindingID("finding:bootout-unknown"),
            postResources: [serviceResource(label: label, status: "mystery")],
            now: now
        )

        XCTAssertEqual(stopped.outcome, .succeeded)
        XCTAssertEqual(unknown.outcome, .failed)
        XCTAssertEqual(unknown.operationResults.first?.errorCode, "postcondition_failed")
    }

    private func confirmedReceipt(
        operation: PlannedOperation,
        findingID: FindingID,
        postResources: [Resource],
        now: Date
    ) async throws -> ActionReceipt {
        let plan = ActionPlan(
            id: ActionPlanID("plan:\(findingID.rawValue)"),
            snapshotID: SnapshotID("snapshot:preview"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: [operation],
            blockers: [],
            affectedRunIDs: [RunID("run:\(findingID.rawValue)")],
            affectedResourceIDs: []
        )
        let scanner = ScriptedSnapshotScanner(snapshots: [
            snapshot(id: "snapshot:preview", findingID: findingID, at: now),
            snapshot(id: "snapshot:confirm", findingID: findingID, at: now),
            snapshot(
                id: "snapshot:post",
                findingID: findingID,
                at: now,
                resources: postResources
            ),
        ])
        let coordinator = ActionCoordinator(
            scanner: scanner,
            planner: FixedPlanner(plan: plan),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: RecordingExecutor(),
            store: PipelineStore(),
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let preview = try await coordinator.preview(findingID: findingID)
        return try await coordinator.confirm(
            findingID: findingID,
            token: try XCTUnwrap(preview.confirmationToken)
        )
    }

    func testPreviewPersistsTokenFreePlanMetadata() async throws {
        let fixture = PipelineFixture(blockers: [])
        let preview = try await fixture.coordinator.preview(findingID: fixture.findingID)
        XCTAssertNotNil(preview.confirmationToken)
        let savedPlan = await fixture.store.savedPlan
        let persisted = try XCTUnwrap(savedPlan)
        XCTAssertEqual(persisted.plan, fixture.plan)
        XCTAssertNil(persisted.confirmationToken)
    }

    func testServiceDispatchesCleanupDismissalAndConfirmedDataReset() async throws {
        let fixture = PipelineFixture(blockers: [])
        let daemonScanner = ServiceScanner(
            snapshot: snapshot(
                id: "snapshot:service",
                findingID: fixture.findingID,
                at: Date()
            )
        )
        let service = AgentDaemonService(
            scanCoordinator: daemonScanner,
            store: fixture.store,
            startupFailure: nil,
            actionCoordinator: fixture.coordinator,
            demoController: nil
        )

        let previewResponse = await service.handle(
            WireRequest(requestID: "preview", body: .planCleanup(fixture.findingID))
        )
        guard case .plan(let preview)? = previewResponse.body else {
            return XCTFail("expected cleanup plan")
        }
        let token = try XCTUnwrap(preview.confirmationToken)
        let confirmResponse = await service.handle(
            WireRequest(
                requestID: "confirm",
                body: .confirmCleanup(
                    findingID: fixture.findingID,
                    confirmationToken: token
                )
            )
        )
        guard case .receipt(let receipt)? = confirmResponse.body else {
            return XCTFail("expected cleanup receipt")
        }
        XCTAssertEqual(receipt.outcome, .succeeded)

        let dismissedResponse = await service.handle(
            WireRequest(requestID: "dismiss", body: .dismissFinding(fixture.findingID))
        )
        XCTAssertEqual(dismissedResponse.body, .findingDismissed(fixture.findingID))
        let dismissed = try await service.latestSnapshot()
        XCTAssertTrue(try XCTUnwrap(dismissed.findings.first).dismissed)

        let operationCountBeforeReset = await fixture.executor.operations.count
        let resetResponse = await service.handle(
            WireRequest(requestID: "reset", body: .resetLocalData)
        )
        let operationCountAfterReset = await fixture.executor.operations.count
        let resetCount = await fixture.store.resetCount
        let prepareForResetCount = await daemonScanner.prepareForResetCount
        XCTAssertEqual(resetResponse.body, .resetAcknowledged)
        XCTAssertEqual(operationCountAfterReset, operationCountBeforeReset)
        XCTAssertEqual(resetCount, 1)
        XCTAssertEqual(prepareForResetCount, 1)
    }

    func testResetFailureRestartsPeriodicScanningAndLeavesCacheEmpty() async throws {
        let fixture = PipelineFixture(blockers: [], resetFailure: TestPipelineError.resetFailed)
        let daemonScanner = ServiceScanner(
            snapshot: snapshot(
                id: "snapshot:before-reset-failure",
                findingID: fixture.findingID,
                at: Date()
            )
        )
        let service = AgentDaemonService(
            scanCoordinator: daemonScanner,
            store: fixture.store,
            startupFailure: nil,
            actionCoordinator: fixture.coordinator,
            demoController: nil
        )

        let response = await service.handle(
            WireRequest(requestID: "reset-failure", body: .resetLocalData)
        )
        let latest = try await daemonScanner.latestSnapshot()
        let starts = await daemonScanner.periodicStartCount
        let stops = await daemonScanner.periodicStopCount

        XCTAssertEqual(response.failure?.code, .internalError)
        XCTAssertNil(latest)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 1)
    }
}

private func captureResult<T: Sendable>(
    _ operation: @Sendable () async throws -> T
) async -> Result<T, Error> {
    do {
        return .success(try await operation())
    } catch {
        return .failure(error)
    }
}

private final class PipelineFixture: @unchecked Sendable {
    let findingID = FindingID("finding:one")
    let scanner: ScriptedSnapshotScanner
    let store: PipelineStore
    let executor = RecordingExecutor()
    let events = EventRecorder()
    let plan: ActionPlan
    let coordinator: ActionCoordinator

    init(blockers: [PlanBlocker], resetFailure: Error? = nil) {
        store = PipelineStore(resetFailure: resetFailure)
        let now = Date()
        let identity = ProcessIdentity(
            uid: UInt32(getuid()),
            pid: 42,
            startedAt: now.addingTimeInterval(-10),
            executablePath: "/usr/local/bin/agent-fixture"
        )
        plan = ActionPlan(
            id: ActionPlanID("plan:one"),
            snapshotID: SnapshotID("snapshot:preview"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: [.terminate(identity: identity)],
            blockers: [],
            affectedRunIDs: [RunID("demo:one")],
            affectedResourceIDs: [ResourceID("process:one")]
        )
        scanner = ScriptedSnapshotScanner(snapshots: [
            snapshot(id: "snapshot:preview", findingID: findingID, at: now),
            snapshot(id: "snapshot:confirmation", findingID: findingID, at: now),
            snapshot(id: "snapshot:post", findingID: findingID, at: now),
        ])
        coordinator = ActionCoordinator(
            scanner: scanner,
            planner: FixedPlanner(plan: plan),
            validator: FixedValidator(blockers: blockers),
            tokenVault: InMemoryTokenVault(),
            executor: executor,
            store: store,
            clock: SystemClock(),
            eventPublisher: { [events] event in await events.append(event) }
        )
    }
}

private actor ScriptedSnapshotScanner: ActionSnapshotScanning {
    private var snapshots: [RuntimeSnapshot]
    private(set) var scanCount = 0

    init(snapshots: [RuntimeSnapshot]) { self.snapshots = snapshots }

    func scanNow(reason _: ScanReason) async throws -> RuntimeSnapshot {
        scanCount += 1
        return snapshots.removeFirst()
    }

    func replaceLastSnapshot(_ snapshot: RuntimeSnapshot) {
        snapshots[snapshots.index(before: snapshots.endIndex)] = snapshot
    }
}

private actor RepeatingSnapshotScanner: ActionSnapshotScanning {
    let snapshot: RuntimeSnapshot

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func scanNow(reason _: ScanReason) async throws -> RuntimeSnapshot { snapshot }
}

private actor ThrowingPostActionScanner: ActionSnapshotScanning {
    let snapshot: RuntimeSnapshot
    private var count = 0

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func scanNow(reason _: ScanReason) async throws -> RuntimeSnapshot {
        count += 1
        if count == 3 { throw TestPipelineError.postActionScanFailed }
        return snapshot
    }
}

private struct FixedPlanner: ActionPlanning {
    let plan: ActionPlan
    func plan(findingID _: FindingID, snapshot _: RuntimeSnapshot) async -> PlanEnvelope {
        PlanEnvelope(plan: plan, confirmationToken: nil)
    }
}

private struct PlanByFindingPlanner: ActionPlanning {
    let plans: [FindingID: ActionPlan]

    func plan(findingID: FindingID, snapshot _: RuntimeSnapshot) async -> PlanEnvelope {
        PlanEnvelope(plan: plans[findingID]!, confirmationToken: nil)
    }
}

private struct FixedValidator: ActionValidating {
    let blockers: [PlanBlocker]
    func planningBlockers(
        finding _: Finding,
        resourceID _: ResourceID,
        against _: RuntimeSnapshot,
        now _: Date
    ) -> [PlanBlocker] { [] }

    func revalidate(
        plan _: ActionPlan,
        against _: RuntimeSnapshot,
        now _: Date
    ) -> [PlanBlocker] { blockers }
}

private actor InMemoryTokenVault: ActionTokenVaulting {
    private var records: [String: ActionPlanID] = [:]
    private var next = 0

    func issue(planID: ActionPlanID, expiresAt _: Date) -> String {
        next += 1
        let token = "token-\(next)"
        records[token] = planID
        return token
    }

    func consume(token: String, planID: ActionPlanID, now _: Date) -> Bool {
        records.removeValue(forKey: token) == planID
    }
}

private actor RecordingExecutor: OperationExecuting {
    private(set) var operations: [PlannedOperation] = []
    func execute(_ operation: PlannedOperation) async -> OperationResult {
        operations.append(operation)
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }
}

private actor GatedConcurrencyExecutor: OperationExecuting {
    private(set) var operations: [PlannedOperation] = []
    private(set) var maximumConcurrent = 0
    private var concurrent = 0
    private var firstStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstRelease: CheckedContinuation<Void, Never>?

    func execute(_ operation: PlannedOperation) async -> OperationResult {
        operations.append(operation)
        concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        let invocation = operations.count
        if invocation == 1 {
            firstStartWaiters.forEach { $0.resume() }
            firstStartWaiters.removeAll()
            await withCheckedContinuation { firstRelease = $0 }
        }
        concurrent -= 1
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }

    func waitUntilFirstInvocationStarts() async {
        if !operations.isEmpty { return }
        await withCheckedContinuation { firstStartWaiters.append($0) }
    }

    func releaseFirstInvocation() {
        firstRelease?.resume()
        firstRelease = nil
    }
}

private actor CancellationAwareExecutor: OperationExecuting {
    private(set) var invocationCount = 0
    private(set) var maximumConcurrent = 0
    private var concurrent = 0
    private var firstStartWaiters: [CheckedContinuation<Void, Never>] = []

    func execute(_ operation: PlannedOperation) async -> OperationResult {
        invocationCount += 1
        let invocation = invocationCount
        concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        if invocation == 1 {
            firstStartWaiters.forEach { $0.resume() }
            firstStartWaiters.removeAll()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                concurrent -= 1
                return OperationResult(
                    operation: operation,
                    succeeded: false,
                    errorCode: "cancelled"
                )
            }
        }
        concurrent -= 1
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }

    func waitUntilFirstInvocationStarts() async {
        if invocationCount > 0 { return }
        await withCheckedContinuation { firstStartWaiters.append($0) }
    }
}

private actor PipelineStore: GroundControlStoring {
    private var snapshotValue: RuntimeSnapshot?
    private(set) var savedPlan: PlanEnvelope?
    private var receipts: [ActionReceipt] = []
    private(set) var resetCount = 0
    private let resetFailure: Error?

    init(resetFailure: Error? = nil) { self.resetFailure = resetFailure }

    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws { snapshotValue = snapshot }
    func latestSnapshot() async throws -> RuntimeSnapshot? { snapshotValue }
    func savePlanMetadata(_ envelope: PlanEnvelope) async throws { savedPlan = envelope }
    func saveReceipt(_ receipt: ActionReceipt) async throws { receipts.append(receipt) }
    func listReceipts(limit: Int) async throws -> [ActionReceipt] { Array(receipts.prefix(limit)) }
    func applyRetention() async throws {}
    func resetLocalData() async throws {
        resetCount += 1
        if let resetFailure { throw resetFailure }
    }
}

private actor EventRecorder {
    private(set) var values: [WireEvent] = []
    func append(_ event: WireEvent) { values.append(event) }
}

private actor ServiceScanner: DaemonScanning {
    private var snapshot: RuntimeSnapshot?
    private(set) var prepareForResetCount = 0
    private(set) var periodicStartCount = 0
    private(set) var periodicStopCount = 0
    private var pauseLease: ScanPauseLease?

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func scanNow(reason _: ScanReason) async throws -> RuntimeSnapshot {
        guard let snapshot else { throw TestPipelineError.noSnapshot }
        return snapshot
    }

    func latestSnapshot() async throws -> RuntimeSnapshot? { snapshot }
    func startPeriodicScan(interval _: Duration) { periodicStartCount += 1 }
    func stopPeriodicScan() { periodicStopCount += 1 }

    func beginExclusiveScanPause() async -> ScanPauseLease {
        let lease = ScanPauseLease(
            resumesPeriodicScanning: periodicStartCount > periodicStopCount
        )
        pauseLease = lease
        stopPeriodicScan()
        return lease
    }

    func scanWhilePaused(
        lease: ScanPauseLease,
        reason: ScanReason
    ) async throws -> RuntimeSnapshot {
        guard pauseLease == lease else { throw TestPipelineError.noSnapshot }
        return try await scanNow(reason: reason)
    }

    func endExclusiveScanPause(_ lease: ScanPauseLease) {
        guard pauseLease == lease else { return }
        pauseLease = nil
        if periodicStartCount > 0 { startPeriodicScan(interval: .seconds(2)) }
    }

    func dismissFinding(_ findingID: FindingID) async throws -> RuntimeSnapshot {
        guard let current = snapshot else { throw TestPipelineError.noSnapshot }
        let findings = current.findings.map { finding -> Finding in
            guard finding.id == findingID else { return finding }
            var result = finding
            result.dismissed = true
            return result
        }
        let updated = RuntimeSnapshot(
            id: SnapshotID("snapshot:dismissed"),
            observedAt: current.observedAt,
            runs: current.runs,
            resources: current.resources,
            edges: current.edges,
            findings: findings,
            capabilityErrors: current.capabilityErrors
        )
        snapshot = updated
        return updated
    }

    func prepareForDataReset() async throws {
        prepareForResetCount += 1
        snapshot = nil
    }
}

private enum TestPipelineError: Error { case noSnapshot, resetFailed, postActionScanFailed }

private func snapshot(
    id: String,
    findingID: FindingID,
    at now: Date,
    resources: [Resource] = []
) -> RuntimeSnapshot {
    let finding = Finding(
        id: findingID,
        kind: .orphanBrowser,
        severity: .warning,
        actionability: .eligible,
        runIDs: [RunID("demo:one")],
        resourceIDs: [ResourceID("process:one")],
        ruleVersion: "test/v1",
        evidence: [
            EvidenceReference(source: "fixture", key: "one", confidence: .verified, observedAt: now)
        ],
        firstObservedAt: now,
        lastObservedAt: now,
        dismissed: false
    )
    return RuntimeSnapshot(
        id: SnapshotID(id),
        observedAt: now,
        runs: [],
        resources: resources,
        edges: [],
        findings: [finding],
        capabilityErrors: []
    )
}

private func actionPlan(
    id: String,
    findingID: FindingID,
    pid: Int32,
    now: Date
) -> ActionPlan {
    let identity = ProcessIdentity(
        uid: UInt32(getuid()),
        pid: pid,
        startedAt: now.addingTimeInterval(-10),
        executablePath: "/usr/local/bin/agent-fixture"
    )
    return ActionPlan(
        id: ActionPlanID(id),
        snapshotID: SnapshotID("snapshot:preview"),
        findingID: findingID,
        createdAt: now,
        expiresAt: now.addingTimeInterval(30),
        operations: [.terminate(identity: identity)],
        blockers: [],
        affectedRunIDs: [RunID("demo:\(pid)")],
        affectedResourceIDs: [ResourceIdentity.process(identity)]
    )
}

private func processResource(for operation: PlannedOperation) -> Resource {
    guard case .terminate(let identity) = operation else {
        fatalError("Expected terminate operation")
    }
    return processResource(identity: identity, commandName: "agent-fixture")
}

private func processResource(identity: ProcessIdentity, commandName: String) -> Resource {
    .process(
        ProcessResource(
            id: ResourceIdentity.process(identity),
            identity: identity,
            parentPID: 1,
            commandName: commandName,
            cpuPercent: 0,
            residentBytes: 0,
            workingDirectory: nil
        )
    )
}

private func serviceResource(label: String, status: String) -> Resource {
    .service(
        ServiceResource(
            id: ResourceIdentity.service(label: label),
            label: label,
            status: status,
            ownerPID: nil
        )
    )
}
