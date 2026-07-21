import XCTest

@testable import DemoLab

final class AgentFixtureOptionsTests: XCTestCase {
    func testBrowserRejectsReusePort() {
        XCTAssertThrowsError(
            try FixtureOptions.parse([
                "agent-fixture", "browser", "--run-id", "browser", "--registry",
                "/tmp/browser.json", "--listen", "49321", "--reuse-port",
            ])
        ) { error in
            XCTAssertEqual(error as? FixtureError, .invalidArguments)
        }
    }

    func testRootRejectsReusePort() {
        XCTAssertThrowsError(
            try FixtureOptions.parse([
                "agent-fixture", "root", "--run-id", "root", "--registry", "/tmp/root.json",
                "--child-port", "49321", "--reuse-port",
            ])
        ) { error in
            XCTAssertEqual(error as? FixtureError, .invalidArguments)
        }
    }

    func testListenerAcceptsReusePort() throws {
        let options = try FixtureOptions.parse([
            "agent-fixture", "listener", "--run-id", "listener", "--registry",
            "/tmp/listener.json", "--listen", "49321", "--reuse-port",
        ])

        XCTAssertEqual(options.mode, .listener)
        XCTAssertTrue(options.reusePort)
    }
}
