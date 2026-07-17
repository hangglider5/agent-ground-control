import XCTest

@testable import GroundControlModel

final class WireContractTests: XCTestCase {
    func testSuccessfulResponseRoundTripsAsBodyOnly() throws {
        let response = WireResponse.success(requestID: "req_success", body: .subscribed)
        let data = try JSONEncoder.groundControl.encode(response)
        let decoded = try JSONDecoder.groundControl.decode(WireResponse.self, from: data)

        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.requestID, "req_success")
        XCTAssertEqual(decoded.body, .subscribed)
        XCTAssertNil(decoded.failure)
    }

    func testFailedResponseRoundTripsAsFailureOnly() throws {
        let failure = WireFailure(code: .daemonUnavailable, message: "agentd is offline", retryable: true)
        let response = WireResponse(requestID: "req_failure", failure: failure)
        let data = try JSONEncoder.groundControl.encode(response)
        let decoded = try JSONDecoder.groundControl.decode(WireResponse.self, from: data)

        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.requestID, "req_failure")
        XCTAssertNil(decoded.body)
        XCTAssertEqual(decoded.failure, failure)
    }

    func testResponseDecodingRejectsBothBodyAndFailure() throws {
        let successData = try JSONEncoder.groundControl.encode(
            WireResponse.success(requestID: "req_both", body: .subscribed)
        )
        let failureData = try JSONEncoder.groundControl.encode(
            WireResponse(
                requestID: "req_both",
                failure: WireFailure(code: .internalError, message: "boom", retryable: false)
            )
        )
        var invalidJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: successData) as? [String: Any])
        let failureJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: failureData) as? [String: Any])
        invalidJSON["failure"] = try XCTUnwrap(failureJSON["failure"])
        let invalidData = try JSONSerialization.data(withJSONObject: invalidJSON)

        XCTAssertThrowsError(try JSONDecoder.groundControl.decode(WireResponse.self, from: invalidData))
    }

    func testResponseDecodingRejectsNeitherBodyNorFailure() throws {
        let invalidData = try JSONSerialization.data(
            withJSONObject: ["protocolVersion": 1, "requestID": "req_neither"]
        )

        XCTAssertThrowsError(try JSONDecoder.groundControl.decode(WireResponse.self, from: invalidData))
    }

    func testListRunsRequestHasStableVersionAndBody() throws {
        let request = WireRequest(requestID: "req_1", body: .listRuns)
        let data = try JSONEncoder.groundControl.encode(request)
        let decoded = try JSONDecoder.groundControl.decode(WireRequest.self, from: data)
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.body, .listRuns)
    }

    func testFullSnapshotReadRoundTripsWithoutDroppingCanonicalEvidence() throws {
        let evidence = EvidenceReference(
            source: "process_observer",
            key: "pid:42",
            confidence: .verified,
            observedAt: Date(timeIntervalSince1970: 100)
        )
        let resource = Resource.process(
            ProcessResource(
                id: ResourceID("process:42"),
                identity: ProcessIdentity(
                    uid: 501,
                    pid: 42,
                    startedAt: Date(timeIntervalSince1970: 90),
                    executablePath: "/usr/bin/example"
                ),
                parentPID: 1,
                commandName: "example",
                cpuPercent: 1,
                residentBytes: 1024,
                workingDirectory: "/tmp"
            )
        )
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot:full"),
            observedAt: Date(timeIntervalSince1970: 100),
            runs: [],
            resources: [resource],
            edges: [
                OwnershipEdge(
                    runID: RunID("run:1"),
                    resourceID: resource.id,
                    kind: "process",
                    confidence: .verified,
                    evidence: [evidence]
                )
            ],
            findings: [],
            capabilityErrors: []
        )
        let request = WireRequest(requestID: "snapshot", body: .snapshot)
        let decodedRequest = try JSONDecoder.groundControl.decode(
            WireRequest.self,
            from: JSONEncoder.groundControl.encode(request)
        )
        let response = WireResponse.success(requestID: "snapshot", body: .snapshot(snapshot))
        let decodedResponse = try JSONDecoder.groundControl.decode(
            WireResponse.self,
            from: JSONEncoder.groundControl.encode(response)
        )

        XCTAssertEqual(decodedRequest.body, .snapshot)
        XCTAssertEqual(decodedResponse.body, .snapshot(snapshot))
    }

    func testProtocolMismatchIsMachineReadable() {
        let error = WireFailure(code: .protocolMismatch, message: "client=2 server=1", retryable: false)
        XCTAssertEqual(error.code.rawValue, "protocol_mismatch")
        XCTAssertFalse(error.retryable)
    }
}
