import Foundation
import GroundControlModel
import XCTest

@testable import ActionPlanner

final class RevalidationTests: XCTestCase {
    func testRevalidationIndependentlyBlocksEverySafetyInvariant() {
        let cases: [(String, RuntimeSnapshot, Date, PlanBlockerCode)] = [
            ("active", PlannerFixtures.snapshot(runState: .active), PlannerFixtures.now, .activeRun),
            ("unknown", PlannerFixtures.snapshot(runState: .unknown), PlannerFixtures.now, .unknownRun),
            (
                "heuristic",
                PlannerFixtures.snapshot(edgeConfidence: .heuristic),
                PlannerFixtures.now,
                .ambiguousOwnership
            ),
            (
                "unknown confidence",
                PlannerFixtures.snapshot(edgeConfidence: .unknown),
                PlannerFixtures.now,
                .ambiguousOwnership
            ),
            (
                "shared",
                PlannerFixtures.snapshot(sharedResource: true),
                PlannerFixtures.now,
                .sharedResource
            ),
            (
                "dirty",
                PlannerFixtures.snapshot(dirtyWorktree: true),
                PlannerFixtures.now,
                .dirtyWorktree
            ),
            (
                "stale",
                PlannerFixtures.snapshot(snapshotAge: 6),
                PlannerFixtures.now,
                .staleSnapshot
            ),
            (
                "changed identity",
                PlannerFixtures.snapshot(
                    changedIdentity: ProcessIdentity(
                        uid: 501,
                        pid: 42,
                        startedAt: Date(timeIntervalSince1970: 20),
                        executablePath: "/bin/other"
                    )
                ),
                PlannerFixtures.now,
                .processIdentityChanged
            ),
            (
                "missing target",
                PlannerFixtures.snapshot(missingTargetResource: true),
                PlannerFixtures.now,
                .processIdentityChanged
            ),
            (
                "capability",
                PlannerFixtures.snapshot(capability: .unavailable(reason: "denied")),
                PlannerFixtures.now,
                .capabilityUnavailable
            ),
            (
                "expired",
                PlannerFixtures.snapshot(),
                PlannerFixtures.now.addingTimeInterval(31),
                .tokenExpired
            ),
        ]
        let validator = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid)
        let plan = PlannerFixtures.terminatePlan()

        for (name, snapshot, now, expected) in cases {
            let blockers = validator.revalidate(plan: plan, against: snapshot, now: now)
            XCTAssertTrue(
                blockers.contains { $0.code == expected },
                "missing \(expected.rawValue) for \(name)"
            )
        }
    }

    func testRevalidationReturnsBlockersInRequiredStableOrder() {
        let plan = PlannerFixtures.terminatePlan(expiresAt: PlannerFixtures.now.addingTimeInterval(-1))
        let snapshot = PlannerFixtures.snapshot(
            runState: .active,
            edgeConfidence: .unknown,
            sharedResource: true,
            dirtyWorktree: true,
            snapshotAge: 6,
            capability: .unavailable(reason: "denied"),
            changedIdentity: ProcessIdentity(
                uid: 501,
                pid: 42,
                startedAt: Date(timeIntervalSince1970: 20),
                executablePath: "/bin/other"
            )
        )

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: plan,
            against: snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertEqual(
            blockers.map(\.code),
            [
                .staleSnapshot,
                .tokenExpired,
                .activeRun,
                .ambiguousOwnership,
                .sharedResource,
                .dirtyWorktree,
                .processIdentityChanged,
                .capabilityUnavailable,
            ]
        )
    }

    func testRevalidationRejectsChangedPortOwner() {
        let fixture = PlannerFixtures.portPlanAndChangedSnapshot()

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: fixture.plan,
            against: fixture.snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertEqual(blockers.map(\.code), [.processIdentityChanged])
    }

    func testRevalidationRejectsChangedServiceLabelOrStatus() {
        let fixtures = PlannerFixtures.servicePlansAndChangedSnapshots()

        for (name, plan, snapshot) in fixtures {
            let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
                plan: plan,
                against: snapshot,
                now: PlannerFixtures.now
            )
            XCTAssertEqual(blockers.map(\.code), [.processIdentityChanged], name)
        }
    }

    func testRevalidationRejectsSameFindingIDDowngradedFromEligible() {
        let plan = PlannerFixtures.terminatePlan()
        let snapshot = PlannerFixtures.snapshot(actionability: .blocked)

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: plan,
            against: snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .capabilityUnavailable })
    }

    func testRevalidationRejectsExpandedAffectedClosure() {
        let fixture = PlannerFixtures.expandedClosureSnapshot()

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: PlannerFixtures.terminatePlan(),
            against: fixture,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .processIdentityChanged })
    }

    func testRevalidationChecksNewActiveSharedOwner() {
        let snapshot = PlannerFixtures.activeSharedOwnerSnapshot()

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: PlannerFixtures.terminatePlan(),
            against: snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .activeRun })
        XCTAssertTrue(blockers.contains { $0.code == .sharedResource })
    }

    func testRevalidationRejectsChangedAffectedRunWithSameResourceAndOperation() {
        let snapshot = PlannerFixtures.replacementOwnerSnapshot()

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: PlannerFixtures.terminatePlan(),
            against: snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .processIdentityChanged })
    }

    func testRevalidationRejectsBrowserMovedWhileOldProcessRemainsAlive() {
        let fixture = PlannerFixtures.browserPlanAndMovedSnapshot()

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: fixture.plan,
            against: fixture.snapshot,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .processIdentityChanged })
    }

    func testRevalidationRejectsChangedBoundOpenClawExecutableIdentity() async throws {
        let original = PlannerFixtures.openClawSnapshot(identity: PlannerFixtures.openClawIdentity)
        let planned = await PlannerFixtures.planner().plan(
            findingID: PlannerFixtures.findingID,
            snapshot: original
        ).plan
        let changedIdentity = ProcessIdentity(
            uid: PlannerFixtures.openClawIdentity.uid,
            pid: PlannerFixtures.openClawIdentity.pid,
            startedAt: PlannerFixtures.openClawIdentity.startedAt.addingTimeInterval(1),
            executablePath: "/usr/local/bin/openclaw"
        )
        let changed = PlannerFixtures.openClawSnapshot(identity: changedIdentity)

        let blockers = ActionValidator(currentUID: PlannerFixtures.rootIdentity.uid).revalidate(
            plan: planned,
            against: changed,
            now: PlannerFixtures.now
        )

        XCTAssertTrue(blockers.contains { $0.code == .processIdentityChanged })
    }
}

extension PlannerFixtures {
    static func terminatePlan(
        expiresAt: Date = now.addingTimeInterval(30)
    ) -> ActionPlan {
        let rootID = processID(for: rootIdentity)
        return ActionPlan(
            id: ActionPlanID("plan:terminate"),
            snapshotID: SnapshotID("snapshot:fixture"),
            findingID: findingID,
            createdAt: now,
            expiresAt: expiresAt,
            operations: [.terminate(identity: rootIdentity)],
            blockers: [],
            affectedRunIDs: [runID],
            affectedResourceIDs: [rootID]
        )
    }

    static func portPlanAndChangedSnapshot() -> (plan: ActionPlan, snapshot: RuntimeSnapshot) {
        let oldProcess = process(
            id: processID(for: rootIdentity),
            identity: rootIdentity,
            parentPID: 1
        )
        let newIdentity = ProcessIdentity(
            uid: 501,
            pid: 44,
            startedAt: Date(timeIntervalSince1970: 12),
            executablePath: "/usr/local/bin/node"
        )
        let newProcess = process(
            id: processID(for: newIdentity),
            identity: newIdentity,
            parentPID: 1
        )
        let portID = ResourceID("port:tcp:127.0.0.1:3000")
        let port = PortResource(
            id: portID,
            transport: "tcp",
            localAddress: "127.0.0.1",
            port: 3000,
            ownerProcessID: newProcess.id
        )
        let run = self.run(
            id: runID,
            state: .orphaned,
            resourceIDs: [portID, oldProcess.id, newProcess.id],
            capability: .available
        )
        let plan = ActionPlan(
            id: ActionPlanID("plan:port"),
            snapshotID: SnapshotID("snapshot:port:old"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: [.terminate(identity: oldProcess.identity)],
            blockers: [],
            affectedRunIDs: [runID],
            affectedResourceIDs: [portID, oldProcess.id]
        )
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot:port:new"),
            observedAt: now,
            runs: [run],
            resources: [.process(oldProcess), .process(newProcess), .port(port)],
            edges: [
                edge(runID: run.id, resourceID: portID),
                edge(runID: run.id, resourceID: oldProcess.id),
                edge(runID: run.id, resourceID: newProcess.id),
            ],
            findings: [finding(runIDs: [run.id], resourceIDs: [portID, newProcess.id])],
            capabilityErrors: []
        )
        return (plan, snapshot)
    }

    static func servicePlansAndChangedSnapshots() -> [(String, ActionPlan, RuntimeSnapshot)] {
        let serviceID = ResourceID("service:com.example.fixture")
        let operation = PlannedOperation.launchctl(
            label: "com.example.fixture",
            action: LaunchctlAction.bootout.rawValue
        )
        let plan = ActionPlan(
            id: ActionPlanID("plan:service"),
            snapshotID: SnapshotID("snapshot:service:old"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: [operation],
            blockers: [],
            affectedRunIDs: [runID],
            affectedResourceIDs: [serviceID]
        )
        func snapshot(label: String, status: String) -> RuntimeSnapshot {
            let service = ServiceResource(
                id: serviceID,
                label: label,
                status: status,
                ownerPID: nil
            )
            let run = self.run(
                id: runID,
                state: .orphaned,
                resourceIDs: [serviceID],
                capability: .available
            )
            return RuntimeSnapshot(
                id: SnapshotID("snapshot:service:new:\(label):\(status)"),
                observedAt: now,
                runs: [run],
                resources: [.service(service)],
                edges: [edge(runID: run.id, resourceID: serviceID)],
                findings: [finding(runIDs: [run.id], resourceIDs: [serviceID])],
                capabilityErrors: []
            )
        }
        return [
            ("label", plan, snapshot(label: "com.example.changed", status: "running")),
            ("status", plan, snapshot(label: "com.example.fixture", status: "loaded")),
        ]
    }

    static func expandedClosureSnapshot() -> RuntimeSnapshot {
        let root = process(id: processID(for: rootIdentity), identity: rootIdentity, parentPID: 1)
        let child = process(id: processID(for: childIdentity), identity: childIdentity, parentPID: 42)
        let run = self.run(
            id: runID,
            state: .orphaned,
            resourceIDs: [root.id, child.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:expanded"),
            observedAt: now,
            runs: [run],
            resources: [.process(root), .process(child)],
            edges: [
                edge(runID: run.id, resourceID: root.id),
                edge(runID: run.id, resourceID: child.id),
            ],
            findings: [finding(runIDs: [run.id], resourceIDs: [root.id])],
            capabilityErrors: []
        )
    }

    static func activeSharedOwnerSnapshot() -> RuntimeSnapshot {
        let root = process(id: processID(for: rootIdentity), identity: rootIdentity, parentPID: 1)
        let orphan = self.run(
            id: runID,
            state: .orphaned,
            resourceIDs: [root.id],
            capability: .available
        )
        let active = self.run(
            id: otherRunID,
            state: .active,
            resourceIDs: [root.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:active-shared"),
            observedAt: now,
            runs: [orphan, active],
            resources: [.process(root)],
            edges: [
                edge(runID: orphan.id, resourceID: root.id),
                edge(runID: active.id, resourceID: root.id),
            ],
            findings: [finding(runIDs: [orphan.id], resourceIDs: [root.id])],
            capabilityErrors: []
        )
    }

    static func replacementOwnerSnapshot() -> RuntimeSnapshot {
        let root = process(id: processID(for: rootIdentity), identity: rootIdentity, parentPID: 1)
        let replacement = self.run(
            id: otherRunID,
            state: .orphaned,
            resourceIDs: [root.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:replacement-owner"),
            observedAt: now,
            runs: [replacement],
            resources: [.process(root)],
            edges: [edge(runID: replacement.id, resourceID: root.id)],
            findings: [finding(runIDs: [replacement.id], resourceIDs: [root.id])],
            capabilityErrors: []
        )
    }

    static func browserPlanAndMovedSnapshot() -> (plan: ActionPlan, snapshot: RuntimeSnapshot) {
        let oldProcess = process(id: processID(for: rootIdentity), identity: rootIdentity, parentPID: 1)
        let newProcess = process(id: processID(for: childIdentity), identity: childIdentity, parentPID: 1)
        let browserID = ResourceID("browser:\(oldProcess.id.rawValue)")
        let movedBrowser = BrowserResource(
            id: browserID,
            processID: newProcess.id,
            family: "chromium",
            externalSessionID: nil
        )
        let run = self.run(
            id: runID,
            state: .orphaned,
            resourceIDs: [browserID, oldProcess.id, newProcess.id],
            capability: .available
        )
        let plan = ActionPlan(
            id: ActionPlanID("plan:browser"),
            snapshotID: SnapshotID("snapshot:browser:old"),
            findingID: findingID,
            createdAt: now,
            expiresAt: now.addingTimeInterval(30),
            operations: [.terminate(identity: oldProcess.identity)],
            blockers: [],
            affectedRunIDs: [runID],
            affectedResourceIDs: [browserID, oldProcess.id]
        )
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot:browser:moved"),
            observedAt: now,
            runs: [run],
            resources: [.process(oldProcess), .process(newProcess), .browser(movedBrowser)],
            edges: [
                edge(runID: run.id, resourceID: browserID),
                edge(runID: run.id, resourceID: oldProcess.id),
                edge(runID: run.id, resourceID: newProcess.id),
            ],
            findings: [finding(runIDs: [run.id], resourceIDs: [browserID])],
            capabilityErrors: []
        )
        return (plan, snapshot)
    }

    static func openClawSnapshot(identity: ProcessIdentity) -> RuntimeSnapshot {
        let process = self.process(id: processID(for: identity), identity: identity, parentPID: 1)
        let service = ServiceResource(
            id: ResourceID("service:ai.openclaw.personal"),
            label: "ai.openclaw.personal",
            status: "running",
            ownerPID: identity.pid
        )
        let run = self.run(
            id: RunID("openclaw:personal"),
            kind: .openClaw,
            state: .orphaned,
            resourceIDs: [process.id, service.id],
            capability: .available
        )
        return RuntimeSnapshot(
            id: SnapshotID("snapshot:openclaw"),
            observedAt: now,
            runs: [run],
            resources: [.process(process), .service(service)],
            edges: [
                edge(runID: run.id, resourceID: process.id),
                edge(runID: run.id, resourceID: service.id),
            ],
            findings: [finding(runIDs: [run.id], resourceIDs: [service.id])],
            capabilityErrors: []
        )
    }
}
