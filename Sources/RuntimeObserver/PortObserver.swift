import Foundation
import GroundControlModel
import SystemSupport

public struct PortObserver: PortObserving {
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = CommandRunner()) {
        self.runner = runner
    }

    public func scan(processes: [ProcessObservation]) async throws -> [PortObservation] {
        let result = try await runner.run(
            CommandRequest(
                executable: "/usr/sbin/lsof",
                arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"],
                environment: [:],
                timeout: .seconds(2),
                maximumOutputBytes: 2 * 1_024 * 1_024
            ))
        let processIDs = Dictionary(
            uniqueKeysWithValues: processes.map { ($0.identity.pid, $0.resourceID) }
        )
        return try Self.parseLsof(String(decoding: result.stdout, as: UTF8.self), processIDs: processIDs)
    }

    public static func parseLsof(
        _ output: String,
        processIDs: [Int32: ResourceID]
    ) throws -> [PortObservation] {
        var currentOwner: ResourceID?
        var rows: [PortObservation] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                currentOwner = Int32(value).flatMap { processIDs[$0] }
            case "n":
                guard let owner = currentOwner, let endpoint = parseEndpoint(value) else { continue }
                rows.append(
                    PortObservation(
                        transport: "tcp",
                        localAddress: endpoint.address,
                        port: endpoint.port,
                        ownerProcessID: owner
                    ))
            default:
                continue
            }
        }
        return rows
    }

    private static func parseEndpoint(_ value: String) -> (address: String, port: UInt16)? {
        if value.first == "[", let closingBracket = value.lastIndex(of: "]") {
            let portStart = value.index(after: closingBracket)
            guard portStart < value.endIndex, value[portStart] == ":" else { return nil }
            let portValue = value[value.index(after: portStart)...]
            guard let port = UInt16(portValue) else { return nil }
            return (String(value[value.index(after: value.startIndex)..<closingBracket]), port)
        }

        guard let separator = value.lastIndex(of: ":"),
            let port = UInt16(value[value.index(after: separator)...])
        else { return nil }
        return (String(value[..<separator]), port)
    }
}
