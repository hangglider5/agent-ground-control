import Foundation
import XCTest

@testable import AgentAdapters

final class StrictJSONTests: XCTestCase {
    func testMaximumDepthAcceptsLimitAndRejectsLimitPlusOne() {
        XCTAssertNotNil(StrictJSON.parse(Self.nestedArrays(depth: 64), maximumDepth: 64))
        XCTAssertNil(StrictJSON.parse(Self.nestedArrays(depth: 65), maximumDepth: 64))
    }

    private static func nestedArrays(depth: Int) -> Data {
        Data((String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)).utf8)
    }
}
