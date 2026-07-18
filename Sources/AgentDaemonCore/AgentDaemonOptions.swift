import Foundation
import SystemSupport

package struct AgentDaemonOptions: Sendable {
    package let dataDirectory: URL?

    package static func parse(_ arguments: [String]) throws -> AgentDaemonOptions {
        if arguments.count == 3,
            arguments[0] == "--foreground",
            arguments[1] == "--data-dir",
            arguments[2].hasPrefix("/")
        {
            return AgentDaemonOptions(
                dataDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true)
            )
        }
        switch arguments {
        case [], ["--foreground"]:
            return AgentDaemonOptions(dataDirectory: nil)
        default:
            throw AgentDaemonOptionsError.invalidInput
        }
    }

    package func paths() throws -> GroundControlPaths {
        guard let dataDirectory else { return try GroundControlPaths.live() }
        return try AgentDaemonPaths.dataDirectory(dataDirectory)
    }
}

package enum AgentDaemonOptionsError: Error, Equatable, Sendable {
    case invalidInput
}
