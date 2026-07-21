import Foundation
import XCTest

@testable import LocalProtocol

final class FrameCodecTests: XCTestCase {
    private struct Message: Codable, Equatable {
        let value: String
    }

    func testAppendAcceptsArbitrarySplitsAndMultipleFrames() throws {
        var codec = FrameCodec(maximumFrameBytes: 64)
        XCTAssertEqual(try codec.append(Data("one".utf8)), [])
        XCTAssertEqual(
            try codec.append(Data("\ntwo\npartial".utf8)),
            [Data("one".utf8), Data("two".utf8)]
        )
        XCTAssertEqual(try codec.append(Data("-end\n".utf8)), [Data("partial-end".utf8)])
    }

    func testAppendRejectsZeroLengthFrame() throws {
        var codec = FrameCodec(maximumFrameBytes: 64)
        XCTAssertThrowsError(try codec.append(Data("\n".utf8))) { error in
            XCTAssertEqual(error as? FrameCodecError, .emptyFrame)
        }
    }

    func testExactlyMaximumFrameIsAccepted() throws {
        var codec = FrameCodec(maximumFrameBytes: 8)
        let frames = try codec.append(Data((String(repeating: "a", count: 8) + "\n").utf8))
        XCTAssertEqual(frames, [Data(String(repeating: "a", count: 8).utf8)])
    }

    func testMaximumPlusOneBufferedFrameIsRejectedWithoutRetainingOverflow() throws {
        var codec = FrameCodec(maximumFrameBytes: 8)
        XCTAssertThrowsError(try codec.append(Data(String(repeating: "a", count: 9).utf8))) {
            error in
            XCTAssertEqual(error as? FrameCodecError, .frameTooLarge)
        }
        XCTAssertEqual(codec.bufferedByteCount, 0)
    }

    func testMaximumPlusOneCompleteFrameIsRejected() throws {
        var codec = FrameCodec(maximumFrameBytes: 8)
        XCTAssertThrowsError(
            try codec.append(Data((String(repeating: "a", count: 9) + "\n").utf8))
        ) { error in
            XCTAssertEqual(error as? FrameCodecError, .frameTooLarge)
        }
    }

    func testTypedEncodingAppendsExactlyOneNewlineAndRoundTrips() throws {
        let codec = FrameCodec(maximumFrameBytes: 1_048_576)
        let encoded = try codec.encode(Message(value: "hello"))
        XCTAssertEqual(encoded.last, 0x0A)
        XCTAssertNotEqual(encoded.dropLast().last, 0x0A)
        XCTAssertEqual(try codec.decode(Message.self, from: Data(encoded.dropLast())), Message(value: "hello"))
    }

    func testTypedDecodeRejectsInvalidUTF8AndInvalidJSON() throws {
        let codec = FrameCodec(maximumFrameBytes: 64)
        XCTAssertThrowsError(try codec.decode(Message.self, from: Data([0xFF]))) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidUTF8)
        }
        XCTAssertThrowsError(try codec.decode(Message.self, from: Data("{".utf8))) { error in
            XCTAssertEqual(error as? FrameCodecError, .invalidJSON)
        }
    }
}
