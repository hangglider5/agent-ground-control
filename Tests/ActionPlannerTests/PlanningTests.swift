import CryptoKit
import Foundation
import GroundControlModel
import SystemSupport
import XCTest

@testable import ActionPlanner

final class PlanningTests: XCTestCase {
    func testPlannerBlocksEverySafetyInvariantWithoutTrustingEligibleFlag() async throws {
        let cases: [(String, RuntimeSnapshot, PlanBlockerCode)] = [
            ("active", PlannerFixtures.snapshot(runState: .active), .activeRun),
            ("unknown", PlannerFixtures.snapshot(runState: .unknown), .unknownRun),
            (
                "heuristic",
                PlannerFixtures.snapshot(edgeConfidence: .heuristic),
                .ambiguousOwnership
            ),
            (
                "unknown confidence",
                PlannerFixtures.snapshot(edgeConfidence: .unknown),
                .ambiguousOwnership
            ),
            ("shared", PlannerFixtures.snapshot(sharedResource: true), .sharedResource),
            ("dirty", PlannerFixtures.snapshot(dirtyWorktree: true), .dirtyWorktree),
            ("stale", PlannerFixtures.snapshot(snapshotAge: 6), .staleSnapshot),
            (
                "unavailable capability",
                PlannerFixtures.snapshot(capability: .unavailable(reason: "observer denied")),
                .capabilityUnavailable
            ),
            (
                "degraded capability",
                PlannerFixtures.snapshot(capability: .degraded(reason: "probe timed out")),
                .capabilityUnavailable
            ),
            (
                "identity/resource mismatch",
                PlannerFixtures.snapshot(inconsistentProcessResourceID: true),
                .processIdentityChanged
            ),
            (
                "missing target",
                PlannerFixtures.snapshot(missingTargetResource: true),
                .processIdentityChanged
            ),
        ]

        for (name, snapshot, expected) in cases {
            let envelope = await PlannerFixtures.planner().plan(
                findingID: try XCTUnwrap(snapshot.findings.first?.id),
                snapshot: snapshot
            )

            XCTAssertTrue(
                envelope.plan.blockers.contains { $0.code == expected },
                "missing \(expected.rawValue) for \(name)"
            )
            XCTAssertNil(envelope.confirmationToken, name)
        }
    }

    func testPlannerRejectsMissingBlockedAndInformationalFindings() async throws {
        let cases: [(String, RuntimeSnapshot, FindingID)] = [
            (
                "missing",
                PlannerFixtures.snapshot(),
                FindingID("finding:does-not-exist")
            ),
            (
                "blocked",
                PlannerFixtures.snapshot(actionability: .blocked),
                PlannerFixtures.findingID
            ),
            (
                "informational",
                PlannerFixtures.snapshot(actionability: .informational),
                PlannerFixtures.findingID
            ),
        ]

        for (name, snapshot, findingID) in cases {
            let result = await PlannerFixtures.planner().plan(
                findingID: findingID,
                snapshot: snapshot
            )

            XCTAssertNil(result.confirmationToken, name)
            XCTAssertEqual(result.plan.blockers.map(\.code), [.capabilityUnavailable], name)
        }
    }

    func testEligibleOrphanGetsThirtySecondTokenAndLeafFirstPlan() async throws {
        let snapshot = PlannerFixtures.snapshot(includeChild: true)
        let envelope = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )

        XCTAssertTrue(envelope.plan.blockers.isEmpty)
        XCTAssertNotNil(envelope.confirmationToken)
        XCTAssertEqual(envelope.plan.createdAt, PlannerFixtures.now)
        XCTAssertEqual(envelope.plan.expiresAt, PlannerFixtures.now.addingTimeInterval(30))
        XCTAssertEqual(
            envelope.plan.operations,
            [
                .terminate(identity: PlannerFixtures.childIdentity),
                .terminate(identity: PlannerFixtures.rootIdentity),
            ]
        )
    }

    func testPlannerOrdersOfficialControlThenLaunchctlThenLeafBeforeParent() async throws {
        let snapshot = PlannerFixtures.mixedOperationSnapshot()
        let envelope = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )

        XCTAssertTrue(envelope.plan.blockers.isEmpty)
        XCTAssertEqual(
            envelope.plan.operations,
            [
                .agentControl(
                    agent: .openClaw,
                    action: AgentControlAction.gatewayStop.rawValue,
                    profile: "personal",
                    executableIdentity: PlannerFixtures.openClawIdentity
                ),
                .launchctl(
                    label: "com.example.fixture",
                    action: LaunchctlAction.bootout.rawValue
                ),
                .terminate(identity: PlannerFixtures.childIdentity),
                .terminate(identity: PlannerFixtures.rootIdentity),
            ]
        )
    }

    func testCanonicalPlanBytesAndIDAreIndependentOfTokenRandomness() async throws {
        let snapshot = PlannerFixtures.snapshot(includeChild: true)
        let first = await PlannerFixtures.planner(randomByte: 1).plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )
        let second = await PlannerFixtures.planner(randomByte: 2).plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )

        XCTAssertNotEqual(first.confirmationToken, second.confirmationToken)
        XCTAssertEqual(first.plan.id, second.plan.id)
        XCTAssertEqual(
            try JSONEncoder.groundControl.encode(first.plan),
            try JSONEncoder.groundControl.encode(second.plan)
        )
        let json = String(decoding: try JSONEncoder.groundControl.encode(first.plan), as: UTF8.self)
        XCTAssertFalse(json.contains(try XCTUnwrap(first.confirmationToken)))
    }

    func testPlanIDBindsAffectedRunClosure() async {
        let originalSnapshot = PlannerFixtures.snapshot()
        let replacement = PlannerFixtures.replacementOwnerSnapshot()
        let replacementWithSameSnapshotID = RuntimeSnapshot(
            id: originalSnapshot.id,
            observedAt: replacement.observedAt,
            runs: replacement.runs,
            resources: replacement.resources,
            edges: replacement.edges,
            findings: replacement.findings,
            capabilityErrors: replacement.capabilityErrors
        )

        let original = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: originalSnapshot
        ).plan
        let changed = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: replacementWithSameSnapshotID
        ).plan

        XCTAssertEqual(original.snapshotID, changed.snapshotID)
        XCTAssertEqual(original.affectedResourceIDs, changed.affectedResourceIDs)
        XCTAssertEqual(original.operations, changed.operations)
        XCTAssertNotEqual(original.affectedRunIDs, changed.affectedRunIDs)
        XCTAssertNotEqual(original.id, changed.id)
    }

    func testPlannerNeverInventsOperationForUnsupportedResource() async throws {
        let snapshot = PlannerFixtures.worktreeOnlySnapshot()
        let result = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )

        XCTAssertTrue(result.plan.operations.isEmpty)
        XCTAssertEqual(result.plan.blockers.map(\.code), [.capabilityUnavailable])
        XCTAssertNil(result.confirmationToken)
    }

    func testOpenClawServiceWithoutObservedExecutableCannotAuthorizeControl() async {
        let snapshot = PlannerFixtures.openClawServiceOnlySnapshot()

        let result = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: snapshot
        )

        XCTAssertTrue(result.plan.operations.isEmpty)
        XCTAssertEqual(result.plan.blockers.map(\.code), [.capabilityUnavailable])
        XCTAssertNil(result.confirmationToken)
    }
}

enum PlannerFixtures {
    static let now = Date(timeIntervalSince1970: 100)
    static let findingID = FindingID("finding:cleanup")
    static let runID = RunID("generic:fixture")
    static let otherRunID = RunID("generic:other")
    static let rootIdentity = ProcessIdentity(
        uid: 501,
        pid: 42,
        startedAt: Date(timeIntervalSince1970: 10),
        executablePath: "/usr/local/bin/node"
    )
    static let childIdentity = ProcessIdentity(
        uid: 501,
        pid: 43,
        startedAt: Date(timeIntervalSince1970: 11),
        executablePath: "/usr/local/bin/node"
    )
    static let openClawIdentity = ProcessIdentity(
        uid: 501,
        pid: 44,
        startedAt: Date(timeIntervalSince1970: 12),
        executablePath: "/opt/homebrew/bin/openclaw"
    )

    static func planner(randomByte: UInt8 = 7) -> ActionPlanner {
        let clock = TestClock(now: now)
        let vault = ConfirmationVault(
            clock: clock,
            randomBytes: { Data(repeating: randomByte, count: 32) }
        )
        return ActionPlanner(
            clock: clock,
            vault: vault,
            validator: ActionValidator(currentUID: rootIdentity.uid)
        )
    }

    static func snapshot(
        runState: RunState = .orphaned,
        edgeConfidence: ConfidenceTier = .verified,
        sharedResource: Bool = false,
        dirtyWorktree: Bool = false,
        snapshotAge: TimeInterval = 0,
        capability: AdapterCapability = .available,
        actionability: FindingActionability = .eligible,
        includeChild: Bool = false,
        inconsistentProcessResourceID: Bool = false,
        missingTargetResource: Bool = false,
        changedIdentity: ProcessIdentity? = nil
    ) -> RuntimeSnapshot {
        let identity = changedIdentity ?? rootIdentity
        let canonicalRootID = processID(for: rootIdentity)
        let rootID = inconsistentProcessResourceID ? ResourceID("process:incorrect") : canonicalRootID
        let root = process(id: rootID, identity: identity, parentPID: 1)
        let child = process(id: processID(for: childIdentity), identity: childIdentity, parentPID: 42)
        let worktree = WorktreeResource(
            id: ResourceID("worktree:fixture"),
            rootPath: "/repo",
            isDirty: dirtyWorktree
        )
        var resources: [Resource] = missingTargetResource ? [] : [.process(root)]
        if includeChild { resources.append(.process(child)) }
        if dirtyWorktree { resources.append(.worktree(worktree)) }

        var targetIDs = [rootID]
        if missingTargetResource { targetIDs = [canonicalRootID] }
        if includeChild { targetIDs.append(child.id) }
        let runResources = targetIDs + (dirtyWorktree ? [worktree.id] : [])
        let run = self.run(
            id: runID,
            state: runState,
            resourceIDs: runResources,
            capability: capability
        )
        var runs = [run]
        var edges = targetIDs.map {
            edge(runID: runID, resourceID: $0, confidence: edgeConfidence)
        }
        if dirtyWorktree {
            edges.append(edge(runID: runID, resourceID: worktree.id))
        }
        if sharedResource {
            let other = self.run(
                id: otherRunID,
                state: .idle,
                resourceIDs: [rootID],
                capability: .available
            )
            runs.append(other)
            edges.append(edge(runID: otherRunID, resourceID: rootID))
        }
        let finding = self.finding(
            runIDs: [runID],
            resourceIDs: targetIDs,
            actionability: actionability
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:fixture"),
            observedAt: now.addingTimeInterval(-snapshotAge),
            runs: runs,
            resources: resources,
            edges: edges,
            findings: [finding],
            capabilityErrors: []
        )
    }

    static func mixedOperationSnapshot() -> RuntimeSnapshot {
        let root = process(id: processID(for: rootIdentity), identity: rootIdentity, parentPID: 1)
        let child = process(id: processID(for: childIdentity), identity: childIdentity, parentPID: 42)
        let openClawProcess = process(
            id: processID(for: openClawIdentity),
            identity: openClawIdentity,
            parentPID: 1
        )
        let genericService = ServiceResource(
            id: ResourceID("service:com.example.fixture"),
            label: "com.example.fixture",
            status: "running",
            ownerPID: nil
        )
        let openClawService = ServiceResource(
            id: ResourceID("service:ai.openclaw.personal"),
            label: "ai.openclaw.personal",
            status: "running",
            ownerPID: nil
        )
        let generic = run(
            id: runID,
            state: .orphaned,
            resourceIDs: [root.id, child.id, genericService.id],
            capability: .available
        )
        let openClaw = run(
            id: RunID("openclaw:personal"),
            kind: .openClaw,
            state: .orphaned,
            resourceIDs: [openClawService.id, openClawProcess.id],
            capability: .available
        )
        let resourceIDs = [
            root.id, child.id, genericService.id, openClawService.id, openClawProcess.id,
        ]
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:mixed"),
            observedAt: now,
            runs: [generic, openClaw],
            resources: [
                .process(root), .process(child), .process(openClawProcess),
                .service(genericService), .service(openClawService),
            ],
            edges: [
                edge(runID: generic.id, resourceID: root.id),
                edge(runID: generic.id, resourceID: child.id),
                edge(runID: generic.id, resourceID: genericService.id),
                edge(runID: openClaw.id, resourceID: openClawService.id),
                edge(runID: openClaw.id, resourceID: openClawProcess.id),
            ],
            findings: [finding(runIDs: [generic.id, openClaw.id], resourceIDs: resourceIDs)],
            capabilityErrors: []
        )
    }

    static func worktreeOnlySnapshot() -> RuntimeSnapshot {
        let worktree = WorktreeResource(
            id: ResourceID("worktree:clean"),
            rootPath: "/repo",
            isDirty: false
        )
        let run = self.run(
            id: runID,
            state: .orphaned,
            resourceIDs: [worktree.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:worktree"),
            observedAt: now,
            runs: [run],
            resources: [.worktree(worktree)],
            edges: [edge(runID: run.id, resourceID: worktree.id)],
            findings: [finding(runIDs: [run.id], resourceIDs: [worktree.id])],
            capabilityErrors: []
        )
    }

    static func openClawServiceOnlySnapshot() -> RuntimeSnapshot {
        let service = ServiceResource(
            id: ResourceID("service:ai.openclaw.personal"),
            label: "ai.openclaw.personal",
            status: "running",
            ownerPID: nil
        )
        let openClaw = run(
            id: RunID("openclaw:personal"),
            kind: .openClaw,
            state: .orphaned,
            resourceIDs: [service.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:openclaw-service-only"),
            observedAt: now,
            runs: [openClaw],
            resources: [.service(service)],
            edges: [edge(runID: openClaw.id, resourceID: service.id)],
            findings: [finding(runIDs: [openClaw.id], resourceIDs: [service.id])],
            capabilityErrors: []
        )
    }

    static func process(
        id: ResourceID,
        identity: ProcessIdentity,
        parentPID: Int32
    ) -> ProcessResource {
        ProcessResource(
            id: id,
            identity: identity,
            parentPID: parentPID,
            commandName: URL(fileURLWithPath: identity.executablePath).lastPathComponent,
            cpuPercent: 0,
            residentBytes: 1_024,
            workingDirectory: "/repo"
        )
    }

    static func processID(for identity: ProcessIdentity) -> ResourceID {
        let value = "\(identity.uid)|\(identity.pid)|\(identity.startedAtMicroseconds)|\(identity.executablePath)"
        let digest = SHA256.hash(data: Data(value.utf8))
        return ResourceID("process:" + digest.map { String(format: "%02x", $0) }.joined())
    }

    static func run(
        id: RunID,
        kind: AgentKind = .generic,
        state: RunState,
        resourceIDs: [ResourceID],
        capability: AdapterCapability
    ) -> AgentRun {
        AgentRun(
            id: id,
            agentKind: kind,
            externalID: id.rawValue.split(separator: ":").last.map(String.init),
            displayName: id.rawValue,
            lifecycle: .ended,
            state: state,
            startedAt: Date(timeIntervalSince1970: 1),
            lastObservedAt: now,
            workingDirectory: "/repo",
            resourceIDs: resourceIDs,
            findingIDs: [findingID],
            capability: capability
        )
    }

    static func edge(
        runID: RunID,
        resourceID: ResourceID,
        confidence: ConfidenceTier = .verified
    ) -> OwnershipEdge {
        OwnershipEdge(
            runID: runID,
            resourceID: resourceID,
            kind: "ownedBy",
            confidence: confidence,
            evidence: [evidence(key: "\(runID.rawValue)|\(resourceID.rawValue)", confidence: confidence)]
        )
    }

    static func finding(
        runIDs: [RunID],
        resourceIDs: [ResourceID],
        actionability: FindingActionability = .eligible
    ) -> Finding {
        Finding(
            id: findingID,
            kind: .orphanProcessTree,
            severity: .warning,
            actionability: actionability,
            runIDs: runIDs,
            resourceIDs: resourceIDs,
            ruleVersion: "orphan-process/v1",
            evidence: [evidence(key: "finding")],
            firstObservedAt: now,
            lastObservedAt: now,
            dismissed: false
        )
    }

    static func evidence(
        key: String,
        confidence: ConfidenceTier = .verified
    ) -> EvidenceReference {
        EvidenceReference(source: "fixture", key: key, confidence: confidence, observedAt: now)
    }
}
