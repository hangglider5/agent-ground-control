import Foundation
import XCTest

@testable import AgentDaemonCore

final class DaemonOptionsTests: XCTestCase {
    func testEmptyArgumentsAndForegroundSelectLivePaths() throws {
        XCTAssertNil(try AgentDaemonOptions.parse([]).dataDirectory)
        XCTAssertNil(try AgentDaemonOptions.parse(["--foreground"]).dataDirectory)
    }

    func testForegroundAbsoluteDataDirectoryIsAccepted() throws {
        let options = try AgentDaemonOptions.parse([
            "--foreground", "--data-dir", "/private/tmp/agc-daemon-options",
        ])

        XCTAssertEqual(options.dataDirectory?.path, "/private/tmp/agc-daemon-options")
    }

    func testUnsupportedAndRelativeArgumentsAreRejected() {
        let invalidArguments = [
            ["--data-dir", "/private/tmp/agc-daemon-options"],
            ["--foreground", "--data-dir", "relative/path"],
            ["--foreground", "--unknown"],
            ["--foreground", "--data-dir", "/private/tmp/agc", "extra"],
        ]

        for arguments in invalidArguments {
            XCTAssertThrowsError(try AgentDaemonOptions.parse(arguments), "\(arguments)") {
                XCTAssertEqual($0 as? AgentDaemonOptionsError, .invalidInput)
            }
        }
    }
}
