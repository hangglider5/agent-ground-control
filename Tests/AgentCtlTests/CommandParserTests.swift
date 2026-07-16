import GroundControlModel
import XCTest

@testable import AgentCtlCore

final class CommandParserTests: XCTestCase {
    func testAcceptsExactReadCommandsAndJSONInFinalPosition() throws {
        XCTAssertEqual(try CommandParser.parse(["status"]), .status(json: false))
        XCTAssertEqual(try CommandParser.parse(["status", "--json"]), .status(json: true))
        XCTAssertEqual(try CommandParser.parse(["runs", "list", "--json"]), .runsList(json: true))
        XCTAssertEqual(
            try CommandParser.parse(["runs", "inspect", "run:one", "--json"]),
            .runsInspect(id: RunID("run:one"), json: true)
        )
        XCTAssertEqual(try CommandParser.parse(["findings", "list"]), .findingsList(json: false))
        XCTAssertEqual(try CommandParser.parse(["receipts", "list"]), .receiptsList(json: false))
    }

    func testRejectsMutationsUnknownFlagsDuplicatesMissingIDsAndExtras() throws {
        for arguments in [
            [], ["cleanup", "x"], ["status", "--verbose"], ["status", "--json", "--json"],
            ["--json", "status"], ["runs", "inspect"], ["runs", "inspect", ""],
            ["runs", "inspect", "--json"], ["runs", "inspect", "--bogus"],
            ["runs", "inspect", "-x", "--json"],
            ["runs", "list", "extra"], ["receipts", "list", "5"],
        ] {
            XCTAssertThrowsError(try CommandParser.parse(arguments), "arguments: \(arguments)")
        }
    }

    func testExitCodeMappingIsExact() {
        XCTAssertEqual(ExitCode.forWireError(.invalidInput), 2)
        XCTAssertEqual(ExitCode.forWireError(.daemonUnavailable), 3)
        XCTAssertEqual(ExitCode.forWireError(.planBlocked), 4)
        XCTAssertEqual(ExitCode.forWireError(.staleConfirmation), 5)
        XCTAssertEqual(ExitCode.forWireError(.actionFailed), 6)
        XCTAssertEqual(ExitCode.forWireError(.protocolMismatch), 7)
        XCTAssertEqual(ExitCode.forWireError(.internalError), 70)
    }
}
