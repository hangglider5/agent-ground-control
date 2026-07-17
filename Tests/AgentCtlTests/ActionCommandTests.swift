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

    func testFailedAndPartiallySucceededReceiptsRenderBeforeCommandExitsSix() throws {
        for outcome in [ActionOutcome.failed, .partiallySucceeded] {
            let receipt = actionReceipt(outcome: outcome)
            let response = WireResponse.success(
                requestID: "confirm-\(outcome.rawValue)",
                body: .receipt(receipt)
            )

            let result = try CommandExecution.result(
                command: .cleanupConfirm(
                    findingID: receipt.findingID,
                    token: "must-not-render",
                    json: false
                ),
                response: response
            )

            XCTAssertEqual(result.exitCode, 6)
            XCTAssertTrue(result.output.contains(receipt.id.rawValue))
            XCTAssertTrue(result.output.contains(outcome.rawValue))
            XCTAssertFalse(result.output.contains("must-not-render"))
        }
    }

    func testSucceededReceiptRendersAndExitsZero() throws {
        let receipt = actionReceipt(outcome: .succeeded)
        let result = try CommandExecution.result(
            command: .cleanupConfirm(
                findingID: receipt.findingID,
                token: "must-not-render",
                json: true
            ),
            response: .success(requestID: "confirm-success", body: .receipt(receipt))
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.output.contains(receipt.id.rawValue))
        XCTAssertFalse(result.output.contains("must-not-render"))
    }

    func testHumanReceiptEnumeratesCompletedFailedAndSkippedOperations() throws {
        let plan = actionPlan()
        let operations = [plan.operations[0], plan.operations[0], plan.operations[0]]
        let receipt = ActionReceipt(
            id: ActionReceiptID("receipt:statuses"),
            planID: plan.id,
            findingID: plan.findingID,
            createdAt: plan.createdAt,
            outcome: .partiallySucceeded,
            preconditionResults: [],
            operationResults: [
                OperationResult(operation: operations[0], status: .completed, errorCode: nil),
                OperationResult(operation: operations[1], status: .failed, errorCode: "failure"),
                OperationResult(
                    operation: operations[2],
                    status: .skipped,
                    errorCode: "prior_operation_failed"
                ),
            ],
            postActionSnapshotID: SnapshotID("snapshot:after")
        )

        let output = try Renderer.render(
            command: .cleanupConfirm(
                findingID: plan.findingID,
                token: "must-not-render",
                json: false
            ),
            response: .success(requestID: "confirm-statuses", body: .receipt(receipt))
        )

        XCTAssertTrue(output.contains("operation.1\tcompleted"))
        XCTAssertTrue(output.contains("operation.2\tfailed"))
        XCTAssertTrue(output.contains("operation.3\tskipped"))
        XCTAssertFalse(output.contains("must-not-render"))
    }

    func testHumanReceiptListEnumeratesPersistedOperationStatuses() throws {
        let plan = actionPlan()
        let receipt = ActionReceipt(
            id: ActionReceiptID("receipt:persisted-statuses"),
            planID: plan.id,
            findingID: plan.findingID,
            createdAt: plan.createdAt,
            outcome: .partiallySucceeded,
            preconditionResults: [],
            operationResults: [
                OperationResult(operation: plan.operations[0], status: .completed, errorCode: nil),
                OperationResult(
                    operation: plan.operations[0],
                    status: .skipped,
                    errorCode: "prior_operation_failed"
                ),
            ],
            postActionSnapshotID: SnapshotID("snapshot:after")
        )

        let output = try Renderer.render(
            command: .receiptsList(json: false),
            response: .success(requestID: "receipt-list-statuses", body: .receipts([receipt]))
        )

        XCTAssertTrue(output.contains("receipt:persisted-statuses\tpartiallySucceeded"))
        XCTAssertTrue(output.contains("operation.1\treceipt:persisted-statuses\tcompleted"))
        XCTAssertTrue(output.contains("operation.2\treceipt:persisted-statuses\tskipped"))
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

private func actionReceipt(outcome: ActionOutcome) -> ActionReceipt {
    let plan = actionPlan()
    return ActionReceipt(
        id: ActionReceiptID("receipt:\(outcome.rawValue)"),
        planID: plan.id,
        findingID: plan.findingID,
        createdAt: plan.createdAt,
        outcome: outcome,
        preconditionResults: [],
        operationResults: [
            OperationResult(
                operation: plan.operations[0],
                succeeded: outcome == .succeeded,
                errorCode: outcome == .succeeded ? nil : "postcondition_failed"
            )
        ],
        postActionSnapshotID: SnapshotID("snapshot:after")
    )
}
