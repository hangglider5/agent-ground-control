import Foundation

indirect enum StrictJSONValue: Sendable {
    case object([String: StrictJSONValue])
    case array([StrictJSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    var object: [String: StrictJSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    var array: [StrictJSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var bool: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    var strictInteger: Int? {
        guard case .number(let token) = self,
            !token.contains("."), !token.contains("e"), !token.contains("E")
        else { return nil }
        return Int(token)
    }
}

enum StrictJSON {
    static let defaultMaximumDepth = 64

    static func parse(
        _ data: Data,
        maximumDepth: Int = defaultMaximumDepth
    ) -> StrictJSONValue? {
        guard maximumDepth > 0 else { return nil }
        var parser = Parser(bytes: Array(data), maximumDepth: maximumDepth)
        return try? parser.parseDocument()
    }

    private struct Parser {
        let bytes: [UInt8]
        let maximumDepth: Int
        var index = 0

        mutating func parseDocument() throws -> StrictJSONValue {
            skipWhitespace()
            let value = try parseValue(depth: 0)
            skipWhitespace()
            guard index == bytes.count else { throw ParseError.invalid }
            return value
        }

        mutating func parseValue(depth: Int) throws -> StrictJSONValue {
            guard index < bytes.count else { throw ParseError.invalid }
            switch bytes[index] {
            case 0x7B:
                guard depth < maximumDepth else { throw ParseError.invalid }
                return try parseObject(depth: depth + 1)
            case 0x5B:
                guard depth < maximumDepth else { throw ParseError.invalid }
                return try parseArray(depth: depth + 1)
            case 0x22: return .string(try parseString())
            case 0x74: try consume("true"); return .bool(true)
            case 0x66: try consume("false"); return .bool(false)
            case 0x6E: try consume("null"); return .null
            case 0x2D, 0x30...0x39: return .number(try parseNumber())
            default: throw ParseError.invalid
            }
        }

        mutating func parseObject(depth: Int) throws -> StrictJSONValue {
            index += 1
            skipWhitespace()
            var object = [String: StrictJSONValue]()
            if consumeIf(0x7D) { return .object(object) }
            while true {
                guard index < bytes.count, bytes[index] == 0x22 else { throw ParseError.invalid }
                let key = try parseString()
                guard object[key] == nil else { throw ParseError.invalid }
                skipWhitespace()
                guard consumeIf(0x3A) else { throw ParseError.invalid }
                skipWhitespace()
                object[key] = try parseValue(depth: depth)
                skipWhitespace()
                if consumeIf(0x7D) { return .object(object) }
                guard consumeIf(0x2C) else { throw ParseError.invalid }
                skipWhitespace()
            }
        }

        mutating func parseArray(depth: Int) throws -> StrictJSONValue {
            index += 1
            skipWhitespace()
            var array = [StrictJSONValue]()
            if consumeIf(0x5D) { return .array(array) }
            while true {
                array.append(try parseValue(depth: depth))
                skipWhitespace()
                if consumeIf(0x5D) { return .array(array) }
                guard consumeIf(0x2C) else { throw ParseError.invalid }
                skipWhitespace()
            }
        }

        mutating func parseString() throws -> String {
            let start = index
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    let token = Data(bytes[start..<index])
                    var wrapped = Data([0x5B])
                    wrapped.append(token)
                    wrapped.append(0x5D)
                    guard let values = try? JSONSerialization.jsonObject(with: wrapped) as? [String],
                        values.count == 1
                    else { throw ParseError.invalid }
                    return values[0]
                }
                if byte < 0x20 { throw ParseError.invalid }
                if byte == 0x5C {
                    index += 1
                    guard index < bytes.count else { throw ParseError.invalid }
                    if bytes[index] == 0x75 {
                        guard index + 4 < bytes.count,
                            bytes[(index + 1)...(index + 4)].allSatisfy(Self.isHex)
                        else { throw ParseError.invalid }
                        index += 4
                    } else if ![0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(bytes[index]) {
                        throw ParseError.invalid
                    }
                }
                index += 1
            }
            throw ParseError.invalid
        }

        mutating func parseNumber() throws -> String {
            let start = index
            if consumeIf(0x2D), index == bytes.count { throw ParseError.invalid }
            if consumeIf(0x30) {
                if index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                    throw ParseError.invalid
                }
            } else {
                guard index < bytes.count, (0x31...0x39).contains(bytes[index]) else {
                    throw ParseError.invalid
                }
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            }
            if consumeIf(0x2E) {
                guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                    throw ParseError.invalid
                }
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            }
            if index < bytes.count, (bytes[index] == 0x65 || bytes[index] == 0x45) {
                index += 1
                if index < bytes.count, (bytes[index] == 0x2B || bytes[index] == 0x2D) {
                    index += 1
                }
                guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else {
                    throw ParseError.invalid
                }
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            }
            guard let token = String(data: Data(bytes[start..<index]), encoding: .utf8) else {
                throw ParseError.invalid
            }
            return token
        }

        mutating func consume(_ literal: StaticString) throws {
            let expected = Array(String(describing: literal).utf8)
            guard index + expected.count <= bytes.count,
                Array(bytes[index..<(index + expected.count)]) == expected
            else { throw ParseError.invalid }
            index += expected.count
        }

        mutating func consumeIf(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        static func isHex(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte)
                || (0x61...0x66).contains(byte)
        }
    }

    private enum ParseError: Error { case invalid }
}
