import Foundation
import SystemSupport
import XCTest

final class ExecutableLocationTests: XCTestCase {
    func testCurrentExecutableIsAnAbsoluteExistingFile() {
        let executable = ExecutableLocation.current

        XCTAssertTrue(executable.path.hasPrefix("/"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))
    }
}
