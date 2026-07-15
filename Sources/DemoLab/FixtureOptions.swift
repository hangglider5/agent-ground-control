import Foundation
import GroundControlModel

package enum FixtureMode: String {
    case root
    case browser
    case listener
}

package struct FixtureOptions {
    package let mode: FixtureMode
    package let runID: RunID
    package let registryURL: URL
    package let childPort: UInt16?
    package let listenPort: UInt16?
    package let exitAfter: Double?
    package let reusePort: Bool

    package static func parse(_ arguments: [String]) throws -> FixtureOptions {
        guard arguments.count >= 2, let mode = FixtureMode(rawValue: arguments[1]) else {
            throw FixtureError.invalidArguments
        }
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var index = 2
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--reuse-port" {
                flags.insert(argument)
                index += 1
                continue
            }
            guard argument.hasPrefix("--"), index + 1 < arguments.count else {
                throw FixtureError.invalidArguments
            }
            values[argument] = arguments[index + 1]
            index += 2
        }

        guard let rawRunID = values["--run-id"],
            let registryPath = values["--registry"]
        else { throw FixtureError.invalidArguments }
        let childPort = try parsePort(values["--child-port"])
        let listenPort = try parsePort(values["--listen"])
        let exitAfter = values["--exit-after"].flatMap(Double.init)
        if values["--exit-after"] != nil, exitAfter == nil || exitAfter! < 0 {
            throw FixtureError.invalidArguments
        }

        switch mode {
        case .root where childPort == nil:
            throw FixtureError.invalidArguments
        case .browser where listenPort == nil, .listener where listenPort == nil:
            throw FixtureError.invalidArguments
        default:
            break
        }
        if flags.contains("--reuse-port"), mode != .listener {
            throw FixtureError.invalidArguments
        }

        return FixtureOptions(
            mode: mode,
            runID: RunID(rawRunID),
            registryURL: URL(fileURLWithPath: registryPath),
            childPort: childPort,
            listenPort: listenPort,
            exitAfter: exitAfter,
            reusePort: flags.contains("--reuse-port")
        )
    }

    private static func parsePort(_ value: String?) throws -> UInt16? {
        guard let value else { return nil }
        guard let port = UInt16(value), port > 0 else { throw FixtureError.invalidArguments }
        return port
    }
}

package enum FixtureError: Error, Equatable {
    case invalidArguments
}
