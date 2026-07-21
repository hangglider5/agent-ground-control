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

    func testFailureRecordsEveryLaterPlannedOperationAsSkipped() async throws {
        let now = Date(timeIntervalSince1970: 100)
        let findingID = FindingID("finding:skipped-operations")
        let operations = (1...3).map { value in
            PlannedOperation.terminate(
                identity: ProcessIdentity(
                    uid: UInt32(getuid()),
                    pid: Int32(80 + value),
                    startedAt: now.addingTimeInterval(-10),
                    executablePath: "/usr/local/bin/agent-fixture"
                )
            )
        }
        let plan = ActionPlan(
            id: ActionPlanID("plan:skipped-operations"),
            snapshotID: SnapshotID("snapshot:preview"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: operations,
            blockers: [],
            affectedRunIDs: [RunID("demo:one")],
            affectedResourceIDs: []
        )
        let coordinator = ActionCoordinator(
            scanner: ScriptedSnapshotScanner(snapshots: [
                snapshot(id: "snapshot:preview", findingID: findingID, at: now),
                snapshot(id: "snapshot:confirmation", findingID: findingID, at: now),
                snapshot(id: "snapshot:post", findingID: findingID, at: now),
            ]),
            planner: FixedPlanner(plan: plan),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: SecondOperationFailsExecutor(),
            store: PipelineStore(),
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let preview = try await coordinator.preview(findingID: findingID)

        let receipt = try await coordinator.confirm(
            findingID: findingID,
            token: try XCTUnwrap(preview.confirmationToken)
        )

        XCTAssertEqual(receipt.operationResults.map(\.operation), operations)
        XCTAssertEqual(receipt.operationResults.map(\.status), [.completed, .failed, .skipped])
        XCTAssertEqual(receipt.operationResults.last?.errorCode, "prior_operation_failed")
        XCTAssertEqual(receipt.outcome, .partiallySucceeded)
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

    func testTerminatePostconditionFailsClosedWhenProcessObservationIsUnavailable()
        async throws
    {
        let now = Date()
        let operation = PlannedOperation.terminate(
            identity: ProcessIdentity(
                uid: UInt32(getuid()),
                pid: 81,
                startedAt: now.addingTimeInterval(-10),
                executablePath: "/usr/local/bin/agent-fixture"
            )
        )

        for errorCode in ["unavailable", "future_unknown_code"] {
            let receipt = try await confirmedReceipt(
                operation: operation,
                findingID: FindingID("finding:process-observation-\(errorCode)"),
                postResources: [],
                postCapabilityErrors: [
                    CapabilityError(
                        capability: "processes",
                        code: errorCode,
                        message: "observation unavailable"
                    )
                ],
                now: now
            )

            XCTAssertEqual(receipt.outcome, .failed, "error code: \(errorCode)")
            XCTAssertEqual(
                receipt.operationResults.first?.errorCode,
                "post_action_observation_failed",
                "error code: \(errorCode)"
            )
        }
    }

    func testTerminatePostconditionIgnoresUnrelatedCapabilityFailures() async throws {
        let now = Date()
        let receipt = try await confirmedReceipt(
            operation: .terminate(
                identity: ProcessIdentity(
                    uid: UInt32(getuid()),
                    pid: 82,
                    startedAt: now.addingTimeInterval(-10),
                    executablePath: "/usr/local/bin/agent-fixture"
                )
            ),
            findingID: FindingID("finding:unrelated-observation"),
            postResources: [],
            postCapabilityErrors: [
                CapabilityError(
                    capability: "ports",
                    code: "unavailable",
                    message: "port observation unavailable"
                )
            ],
            now: now
        )

        XCTAssertEqual(receipt.outcome, .succeeded)
        XCTAssertNil(receipt.operationResults.first?.errorCode)
    }

    func testLaunchctlPostconditionFailsClosedWhenLaunchdObservationIsUnavailable()
        async throws
    {
        let receipt = try await confirmedReceipt(
            operation: .launchctl(
                label: "com.example.agent",
                action: LaunchctlAction.bootout.rawValue
            ),
            findingID: FindingID("finding:launchd-observation"),
            postResources: [],
            postCapabilityErrors: [
                CapabilityError(
                    capability: "launchd",
                    code: "unavailable",
                    message: "launchd observation unavailable"
                )
            ],
            now: Date()
        )

        XCTAssertEqual(receipt.outcome, .failed)
        XCTAssertEqual(
            receipt.operationResults.first?.errorCode,
            "post_action_observation_failed"
        )
    }

    private func confirmedReceipt(
        operation: PlannedOperation,
        findingID: FindingID,
        postResources: [Resource],
        postCapabilityErrors: [CapabilityError] = [],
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
                resources: postResources,
                capabilityErrors: postCapabilityErrors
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

        let snapshotAfterReset = await service.handle(
            WireRequest(requestID: "snapshot-after-reset", body: .snapshot)
        )
        guard case .snapshot(let emptySnapshot)? = snapshotAfterReset.body else {
            return XCTFail("reset acknowledgement must be followed by a readable snapshot")
        }
        XCTAssertTrue(emptySnapshot.runs.isEmpty)
        XCTAssertTrue(emptySnapshot.resources.isEmpty)
        XCTAssertTrue(emptySnapshot.edges.isEmpty)
        XCTAssertTrue(emptySnapshot.findings.isEmpty)

        let receiptsAfterReset = await service.handle(
            WireRequest(requestID: "receipts-after-reset", body: .listReceipts(limit: 10))
        )
        XCTAssertEqual(receiptsAfterReset.body, .receipts([]))
    }

    func testResetFailureRestartsPeriodicScanningAndLeavesCacheEmpty() async throws {
        let fixture = PipelineFixture(blockers: [], resetFailure: TestPipelineError.resetFailed)
        let stalePreview = try await fixture.coordinator.preview(findingID: fixture.findingID)
        let staleToken = try XCTUnwrap(stalePreview.confirmationToken)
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
        await daemonScanner.startPeriodicScan(interval: .seconds(60))

        let response = await service.handle(
            WireRequest(requestID: "reset-failure", body: .resetLocalData)
        )
        let latest = try await daemonScanner.latestSnapshot()
        let starts = await daemonScanner.periodicStartCount
        let stops = await daemonScanner.periodicStopCount

        XCTAssertEqual(response.failure?.code, .internalError)
        XCTAssertNil(latest)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 1)
        do {
            _ = try await fixture.coordinator.confirm(
                findingID: fixture.findingID,
                token: staleToken
            )
            XCTFail("Reset failure must still invalidate pre-reset action state")
        } catch let failure as WireFailure {
            XCTAssertEqual(failure.code, .staleConfirmation)
        }
        let retryPreview = try await fixture.coordinator.preview(findingID: fixture.findingID)
        XCTAssertNotNil(retryPreview.confirmationToken)
        let gateState = await fixture.coordinator.transactionGateDebugState()
        XCTAssertEqual(gateState.activeHolderCount, 0)
        XCTAssertEqual(gateState.waiterCount, 0)
        XCTAssertEqual(gateState.pendingAcquireCount, 0)
        XCTAssertEqual(gateState.cancelledBeforeEnqueueCount, 0)
    }

    func testRepeatedAcquireCancellationLeavesNoGateBookkeepingOrDeadlock() async throws {
        let gate = ConfirmationGate()

        for _ in 0..<500 {
            let holder = try await gate.acquire()
            let queuedAcquire = Task { try await gate.acquire() }
            for _ in 0..<10_000 {
                if await gate.debugState().waiterCount == 1 { break }
                await Task.yield()
            }
            queuedAcquire.cancel()
            await gate.release(holder)
            switch await queuedAcquire.result {
            case .success(let lease):
                await gate.release(lease)
            case .failure(let error):
                XCTAssertTrue(error is CancellationError)
            }
        }

        let state = await gate.debugState()
        XCTAssertEqual(state.activeHolderCount, 0)
        XCTAssertEqual(state.waiterCount, 0)
        XCTAssertEqual(state.pendingAcquireCount, 0)
        XCTAssertEqual(state.cancelledBeforeEnqueueCount, 0)

        let finalLease = try await gate.acquire()
        await gate.release(finalLease)
        let finalState = await gate.debugState()
        XCTAssertEqual(finalState, state)
    }

    func testCancellationAfterActiveGrantDoesNotLeakPreEnqueueBookkeeping() async throws {
        let barrier = GateGrantBarrier()
        let gate = ConfirmationGate(
            onGrant: { _ in await barrier.pauseFirstGrant() },
            onCancel: { _ in await barrier.observeCancellation() }
        )
        let acquire = Task { try await gate.acquire() }
        await barrier.waitUntilFirstGrantPauses()

        acquire.cancel()
        await barrier.waitUntilCancellationIsObserved()
        await barrier.releaseFirstGrant()
        let lease = try await acquire.value
        await gate.release(lease)

        let state = await gate.debugState()
        XCTAssertEqual(state.activeHolderCount, 0)
        XCTAssertEqual(state.waiterCount, 0)
        XCTAssertEqual(state.pendingAcquireCount, 0)
        XCTAssertEqual(state.cancelledBeforeEnqueueCount, 0)
    }

    func testResetWaitsForReceiptCommitThenClearsAllActionAndSnapshotState() async throws {
        let now = Date()
        let firstFinding = FindingID("finding:reset-active")
        let secondFinding = FindingID("finding:reset-pending")
        let firstPlan = actionPlan(
            id: "plan:reset-active",
            findingID: firstFinding,
            pid: 91,
            now: now
        )
        let secondPlan = actionPlan(
            id: "plan:reset-pending",
            findingID: secondFinding,
            pid: 92,
            now: now
        )
        let actionScanner = RepeatingSnapshotScanner(
            snapshot: snapshot(id: "snapshot:action-reset", findingID: firstFinding, at: now)
        )
        let executor = GatedConcurrencyExecutor()
        let store = PipelineStore(
            snapshot: snapshot(id: "snapshot:stored-reset", findingID: firstFinding, at: now)
        )
        let coordinator = ActionCoordinator(
            scanner: actionScanner,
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
        let daemonScanner = ServiceScanner(
            snapshot: snapshot(id: "snapshot:daemon-reset", findingID: firstFinding, at: now)
        )
        await daemonScanner.startPeriodicScan(interval: .seconds(60))
        let service = AgentDaemonService(
            scanCoordinator: daemonScanner,
            store: store,
            startupFailure: nil,
            actionCoordinator: coordinator
        )

        let confirmation = Task {
            try await coordinator.confirm(findingID: firstFinding, token: firstToken)
        }
        await executor.waitUntilFirstInvocationStarts()
        let reset = Task {
            await service.handle(WireRequest(requestID: "reset-racing-confirm", body: .resetLocalData))
        }
        for _ in 0..<1_000 { await Task.yield() }
        let resetCountWhileConfirmationRuns = await store.resetCount
        XCTAssertEqual(
            resetCountWhileConfirmationRuns,
            0,
            "Reset must wait through receipt persistence"
        )

        await executor.releaseFirstInvocation()
        _ = try await confirmation.value
        let resetResponse = await reset.value
        XCTAssertEqual(resetResponse.body, .resetAcknowledged)

        let receipts = try await store.listReceipts(limit: 10)
        let savedPlan = await store.savedPlan
        let storedSnapshot = try await store.latestSnapshot()
        let daemonSnapshot = try await daemonScanner.latestSnapshot()
        XCTAssertTrue(receipts.isEmpty)
        XCTAssertNil(savedPlan)
        XCTAssertNil(storedSnapshot)
        XCTAssertEqual(daemonSnapshot?.runs, [])
        XCTAssertEqual(daemonSnapshot?.resources, [])
        XCTAssertEqual(daemonSnapshot?.edges, [])
        XCTAssertEqual(daemonSnapshot?.findings, [])
        do {
            _ = try await coordinator.confirm(findingID: secondFinding, token: secondToken)
            XCTFail("A token issued before reset must be stale")
        } catch let failure as WireFailure {
            XCTAssertEqual(failure.code, .staleConfirmation)
        }
    }

    func testResetBlocksNewPreviewUntilStoreResetFinishes() async throws {
        let now = Date()
        let findingID = FindingID("finding:preview-during-reset")
        let plan = actionPlan(id: "plan:preview-during-reset", findingID: findingID, pid: 93, now: now)
        let actionScanner = RepeatingSnapshotScanner(
            snapshot: snapshot(id: "snapshot:preview-during-reset", findingID: findingID, at: now)
        )
        let store = PipelineStore(gateReset: true)
        let coordinator = ActionCoordinator(
            scanner: actionScanner,
            planner: FixedPlanner(plan: plan),
            validator: FixedValidator(blockers: []),
            tokenVault: InMemoryTokenVault(),
            executor: RecordingExecutor(),
            store: store,
            clock: SystemClock(),
            eventPublisher: { _ in }
        )
        let service = AgentDaemonService(
            scanCoordinator: ServiceScanner(
                snapshot: snapshot(id: "snapshot:daemon-preview-reset", findingID: findingID, at: now)
            ),
            store: store,
            startupFailure: nil,
            actionCoordinator: coordinator
        )

        let reset = Task {
            await service.handle(WireRequest(requestID: "reset-block-preview", body: .resetLocalData))
        }
        await store.waitUntilResetStarts()
        let preview = Task { try await coordinator.preview(findingID: findingID) }
        for _ in 0..<1_000 { await Task.yield() }
        let countDuringReset = await actionScanner.scanCount
        XCTAssertEqual(countDuringReset, 0)

        await store.releaseReset()
        let resetResponse = await reset.value
        let previewResponse = try await preview.value
        let finalScanCount = await actionScanner.scanCount
        XCTAssertEqual(resetResponse.body, .resetAcknowledged)
        XCTAssertNotNil(previewResponse.confirmationToken)
        XCTAssertEqual(finalScanCount, 1)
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
    private(set) var scanCount = 0

    init(snapshot: RuntimeSnapshot) { self.snapshot = snapshot }

    func scanNow(reason _: ScanReason) async throws -> RuntimeSnapshot {
        scanCount += 1
        return snapshot
    }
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

    func invalidateAll() { records.removeAll() }
}

private actor RecordingExecutor: OperationExecuting {
    private(set) var operations: [PlannedOperation] = []
    func execute(_ operation: PlannedOperation) async -> OperationResult {
        operations.append(operation)
        return OperationResult(operation: operation, succeeded: true, errorCode: nil)
    }
}

private actor SecondOperationFailsExecutor: OperationExecuting {
    private var count = 0

    func execute(_ operation: PlannedOperation) async -> OperationResult {
        count += 1
        return OperationResult(
            operation: operation,
            succeeded: count != 2,
            errorCode: count == 2 ? "fixture_failure" : nil
        )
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

private actor GateGrantBarrier {
    private var didPause = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?
    private var didObserveCancellation = false
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseFirstGrant() async {
        guard !didPause else { return }
        didPause = true
        pauseWaiters.forEach { $0.resume() }
        pauseWaiters.removeAll()
        await withCheckedContinuation { release = $0 }
    }

    func waitUntilFirstGrantPauses() async {
        if didPause { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    func releaseFirstGrant() {
        release?.resume()
        release = nil
    }

    func observeCancellation() {
        didObserveCancellation = true
        cancellationWaiters.forEach { $0.resume() }
        cancellationWaiters.removeAll()
    }

    func waitUntilCancellationIsObserved() async {
        if didObserveCancellation { return }
        await withCheckedContinuation { cancellationWaiters.append($0) }
    }
}

private actor PipelineStore: GroundControlStoring {
    private var snapshotValue: RuntimeSnapshot?
    private(set) var savedPlan: PlanEnvelope?
    private var receipts: [ActionReceipt] = []
    private(set) var resetCount = 0
    private let resetFailure: Error?
    private let gateReset: Bool
    private var resetStarted = false
    private var resetStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var resetRelease: CheckedContinuation<Void, Never>?

    init(
        resetFailure: Error? = nil,
        snapshot: RuntimeSnapshot? = nil,
        gateReset: Bool = false
    ) {
        self.resetFailure = resetFailure
        snapshotValue = snapshot
        self.gateReset = gateReset
    }

    func saveSnapshot(_ snapshot: RuntimeSnapshot) async throws { snapshotValue = snapshot }
    func saveSnapshotApplyingRetention(_ snapshot: RuntimeSnapshot) async throws -> Date {
        snapshotValue = snapshot
        return Date()
    }
    func latestSnapshot() async throws -> RuntimeSnapshot? { snapshotValue }
    func savePlanMetadata(_ envelope: PlanEnvelope) async throws { savedPlan = envelope }
    func saveReceipt(_ receipt: ActionReceipt) async throws { receipts.append(receipt) }
    func listReceipts(limit: Int) async throws -> [ActionReceipt] { Array(receipts.prefix(limit)) }
    func applyRetention() async throws -> Date { Date() }
    func resetLocalData() async throws {
        resetCount += 1
        resetStarted = true
        resetStartWaiters.forEach { $0.resume() }
        resetStartWaiters.removeAll()
        if gateReset {
            await withCheckedContinuation { resetRelease = $0 }
        }
        if let resetFailure { throw resetFailure }
        snapshotValue = nil
        savedPlan = nil
        receipts.removeAll()
    }

    func waitUntilResetStarts() async {
        if resetStarted { return }
        await withCheckedContinuation { resetStartWaiters.append($0) }
    }

    func releaseReset() {
        resetRelease?.resume()
        resetRelease = nil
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

    func beginExclusiveScanPause() async throws -> ScanPauseLease {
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

    func endExclusiveScanPause(_ lease: ScanPauseLease) async {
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

    func installEmptySnapshotAfterDataReset() async throws -> RuntimeSnapshot {
        let empty = RuntimeSnapshot(
            id: SnapshotID("snapshot:empty-after-reset"),
            observedAt: Date(),
            runs: [],
            resources: [],
            edges: [],
            findings: [],
            capabilityErrors: []
        )
        snapshot = empty
        return empty
    }
}

private enum TestPipelineError: Error { case noSnapshot, resetFailed, postActionScanFailed }

private func snapshot(
    id: String,
    findingID: FindingID,
    at now: Date,
    resources: [Resource] = [],
    capabilityErrors: [CapabilityError] = []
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
        capabilityErrors: capabilityErrors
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
