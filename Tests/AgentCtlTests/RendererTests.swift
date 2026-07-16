import Foundation
import GroundControlModel
import XCTest

@testable import AgentCtlCore

final class RendererTests: XCTestCase {
    func testJSONUsesStableSchemaEnvelopeAndSortedRuns() throws {
        let second = makeRun(id: "run:b", name: "B")
        let first = makeRun(id: "run:a", name: "A")
        let response = WireResponse.success(requestID: "r", body: .runs([second, first]))
        let output = try Renderer.render(command: .runsList(json: true), response: response)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["command"] as? String, "runs.list")
        let data = try XCTUnwrap(object["data"] as? [[String: Any]])
        XCTAssertEqual(data.compactMap { $0["id"] as? String }, ["run:a", "run:b"])
        XCTAssertFalse(output.contains("requestID"))
    }

    func testHumanOutputIsSortedAndControlCharactersAreSanitized() throws {
        let response = WireResponse.success(
            requestID: "r",
            body: .runs([
                makeRun(id: "run:b", name: "B\nsecret"), makeRun(id: "run:a", name: "A"),
            ])
        )
        let output = try Renderer.render(command: .runsList(json: false), response: response)
        XCTAssertEqual(output.split(separator: "\n").map(String.init), ["run:a\tidle\tA", "run:b\tidle\tB secret"])
    }

    func testFailureRenderingUsesOnlyStableSafeMessage() throws {
        let response = WireResponse(
            requestID: "r",
            failure: WireFailure(code: .internalError, message: "/private/secret raw error", retryable: false)
        )
        XCTAssertThrowsError(try Renderer.render(command: .status(json: false), response: response)) {
            error in
            XCTAssertEqual(error as? RendererError, .wireFailure(.internalError))
            XCTAssertFalse(String(describing: error).contains("secret"))
        }
    }
}

private func makeRun(id: String, name: String) -> AgentRun {
    AgentRun(
        id: RunID(id),
        agentKind: .generic,
        externalID: nil,
        displayName: name,
        lifecycle: .live,
        state: .idle,
        startedAt: nil,
        lastObservedAt: Date(timeIntervalSince1970: 1),
        workingDirectory: nil,
        resourceIDs: [],
        findingIDs: [],
        capability: .available
    )
}
