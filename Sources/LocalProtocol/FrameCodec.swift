import Foundation
import GroundControlModel

public enum FrameCodecError: Error, Equatable, Sendable {
    case emptyFrame
    case frameTooLarge
    case invalidUTF8
    case invalidJSON
}

public struct FrameCodec: Sendable {
    public static let defaultMaximumFrameBytes = 1_048_576

    public let maximumFrameBytes: Int
    private var buffer = Data()

    public init(maximumFrameBytes: Int = Self.defaultMaximumFrameBytes) {
        self.maximumFrameBytes = max(1, maximumFrameBytes)
        buffer.reserveCapacity(min(self.maximumFrameBytes, 16_384))
    }

    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ chunk: Data) throws -> [Data] {
        var frames: [Data] = []
        var segmentStart = chunk.startIndex

        for index in chunk.indices where chunk[index] == 0x0A {
            let segment = chunk[segmentStart..<index]
            guard buffer.count <= maximumFrameBytes - segment.count else {
                buffer.removeAll(keepingCapacity: false)
                throw FrameCodecError.frameTooLarge
            }
            buffer.append(contentsOf: segment)
            guard !buffer.isEmpty else {
                throw FrameCodecError.emptyFrame
            }
            frames.append(buffer)
            buffer.removeAll(keepingCapacity: true)
            segmentStart = chunk.index(after: index)
        }

        let remainder = chunk[segmentStart..<chunk.endIndex]
        guard buffer.count <= maximumFrameBytes - remainder.count else {
            buffer.removeAll(keepingCapacity: false)
            throw FrameCodecError.frameTooLarge
        }
        buffer.append(contentsOf: remainder)
        return frames
    }

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let payload: Data
        do {
            payload = try JSONEncoder.groundControl.encode(value)
        } catch {
            throw FrameCodecError.invalidJSON
        }
        guard !payload.isEmpty else { throw FrameCodecError.emptyFrame }
        guard payload.count <= maximumFrameBytes else { throw FrameCodecError.frameTooLarge }
        var framed = payload
        framed.append(0x0A)
        return framed
    }

    public func decode<T: Decodable>(_ type: T.Type, from frame: Data) throws -> T {
        guard !frame.isEmpty else { throw FrameCodecError.emptyFrame }
        guard frame.count <= maximumFrameBytes else { throw FrameCodecError.frameTooLarge }
        guard String(data: frame, encoding: .utf8) != nil else {
            throw FrameCodecError.invalidUTF8
        }
        do {
            return try JSONDecoder.groundControl.decode(type, from: frame)
        } catch {
            throw FrameCodecError.invalidJSON
        }
    }
}
