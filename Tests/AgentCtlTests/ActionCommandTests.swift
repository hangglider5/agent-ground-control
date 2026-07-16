import Foundation
import GroundControlModel
import XCTest

@testable import AgentCtlCore

final class ActionCommandTests: XCTestCase {
    func testParsesExactActionGrammar() throws {
        XCTAssertEqual(
            try CommandParser.parse(["cleanup", "finding:one", "--dry-run"]),
            .cleanupDryRun(findingID: FindingID("finding:one"), json: false)
        )
        XCTAssertEqual(
            try CommandParser.parse(["cleanup", "finding:one", "--dry-run", "--json"]),
            .cleanupDryRun(findingID: FindingID("finding:one"), json: true)
        )
        XCTAssertEqual(
            try CommandParser.parse([
                "cleanup", "finding:one", "--confirm", "token-value", "--json",
            ]),
            .cleanupConfirm(
                findingID: FindingID("finding:one"), token: "token-value", json: true)
        )
        XCTAssertEqual(try CommandParser.parse(["demo", "start"]), .demo(.start, json: false))
        XCTAssertEqual(try CommandParser.parse(["demo", "stop", "--json"]), .demo(.stop, json: true))
        XCTAssertEqual(try CommandParser.parse(["demo", "status"]), .demo(.status, json: false))
        XCTAssertEqual(
            try CommandParser.parse(["data", "reset", "--confirm", "--json"]),
            .dataReset(json: true)
        )
    }

    func testRejectsUnsafeOrAmbiguousActionGrammar() {
        for arguments in [
            ["cleanup", "finding:one"],
            ["cleanup", "finding:one", "--confirm"],
            ["cleanup", "finding:one", "--dry-run", "--confirm", "token"],
            ["cleanup", "finding:one", "--confirm", "token", "--confirm", "other"],
            ["cleanup", "--dry-run", "finding:one"],
            ["demo", "start", "extra"],
            ["demo", "unknown"],
            ["data", "reset"],
            ["data", "reset", "--json"],
            ["data", "reset", "--confirm", "extra"],
        ] {
            XCTAssertThrowsError(try CommandParser.parse(arguments), "arguments: \(arguments)")
        }
    }

    func testDryRunJSONContainsTokenAndReceiptJSONDoesNot() throws {
        let plan = actionPlan()
        let token = "dry-run-only-token"
        let preview = WireResponse.success(
            requestID: "preview",
            body: .plan(PlanEnvelope(plan: plan, confirmationToken: token))
        )
        let previewOutput = try Renderer.render(
            command: .cleanupDryRun(findingID: plan.findingID, json: true),
            response: preview
        )
        XCTAssertTrue(previewOutput.contains(token))

        let receipt = ActionReceipt(
            id: ActionReceiptID("receipt:one"),
            planID: plan.id,
            findingID: plan.findingID,
            createdAt: plan.createdAt,
            outcome: .succeeded,
            preconditionResults: [],
            operationResults: [
                OperationResult(operation: plan.operations[0], succeeded: true, errorCode: nil)
            ],
            postActionSnapshotID: SnapshotID("snapshot:after")
        )
        let confirmed = WireResponse.success(requestID: "confirm", body: .receipt(receipt))
        let receiptOutput = try Renderer.render(
            command: .cleanupConfirm(
                findingID: plan.findingID, token: token, json: true),
            response: confirmed
        )
        XCTAssertFalse(receiptOutput.contains(token))
        XCTAssertTrue(receiptOutput.contains("receipt:one"))
    }

    func testDaemonAndRendererUseCanonicalPlanBytes() throws {
        let envelope = PlanEnvelope(plan: actionPlan(), confirmationToken: "token")
        let response = WireResponse.success(requestID: "preview", body: .plan(envelope))
        XCTAssertEqual(
            try response.canonicalPlanData(),
            try Renderer.canonicalPlanData(from: response)
        )
    }
}

private func actionPlan() -> ActionPlan {
    let identity = ProcessIdentity(
        uid: 501,
        pid: 42,
        startedAt: Date(timeIntervalSince1970: 100),
        executablePath: "/usr/local/bin/agent-fixture"
    )
    return ActionPlan(
        id: ActionPlanID("plan:one"),
        snapshotID: SnapshotID("snapshot:before"),
        findingID: FindingID("finding:one"),
        createdAt: Date(timeIntervalSince1970: 200),
        expiresAt: Date(timeIntervalSince1970: 230),
        operations: [.terminate(identity: identity)],
        blockers: [],
        affectedRunIDs: [RunID("demo:one")],
        affectedResourceIDs: [ResourceID("process:one")]
    )
}
