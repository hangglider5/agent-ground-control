import XCTest

@testable import GroundControlModel

final class WireContractTests: XCTestCase {
    func testListRunsRequestHasStableVersionAndBody() throws {
        let request = WireRequest(requestID: "req_1", body: .listRuns)
        let data = try JSONEncoder.groundControl.encode(request)
        let decoded = try JSONDecoder.groundControl.decode(WireRequest.self, from: data)
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.body, .listRuns)
    }

    func testProtocolMismatchIsMachineReadable() {
        let error = WireFailure(code: .protocolMismatch, message: "client=2 server=1", retryable: false)
        XCTAssertEqual(error.code.rawValue, "protocol_mismatch")
        XCTAssertFalse(error.retryable)
    }
}
