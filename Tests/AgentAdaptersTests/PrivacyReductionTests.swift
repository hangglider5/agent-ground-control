import Foundation
import GroundControlModel
import RuntimeObserver
import XCTest

@testable import AgentAdapters

final class PrivacyReductionTests: XCTestCase {
    func testAdapterResultSchemaHasNoRawPayloadOrLogFields() throws {
        let result = AdapterProbeResult(
            adapter: .codex,
            capability: .unavailable(reason: "codex_observer_protocol_unsupported"),
            identities: [],
            detectedVersion: nil
        )
        let data = try JSONEncoder.groundControl.encode(result)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            ["adapter", "capability", "identities"]
        )
        for prohibited in [
            "rawPayload", "stdout", "stderr", "transcript", "preview", "title", "model", "token",
        ] {
            XCTAssertNil(object[prohibited])
        }
    }
}
