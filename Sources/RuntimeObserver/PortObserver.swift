import Foundation
import GroundControlModel
import SystemSupport

public enum PortObserverError: Error, Equatable {
    case conflictingResourceIDs(pid: Int32)
}

public struct PortObserver: PortObserving {
    private struct RowKey: Hashable {
        let transport: String
        let localAddress: String
        let port: UInt16
        let ownerProcessID: ResourceID
    }

    private static let maximumProcessIDsPerRequest = 256
    private static let maximumAccumulatedOutputBytes = 2 * 1_024 * 1_024
    private static let scanTimeout: Duration = .seconds(2)

    private let runner: any CommandRunning
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    public init(runner: any CommandRunning = CommandRunner()) {
        self.runner = runner
        monotonicNow = { ContinuousClock.now }
    }

    init(
        runner: any CommandRunning,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.runner = runner
        self.monotonicNow = monotonicNow
    }

    public func scan(processes: [ProcessObservation]) async throws -> [PortObservation] {
        guard !processes.isEmpty else { return [] }
        let deadline = monotonicNow().advanced(by: Self.scanTimeout)

        var processIDs: [Int32: ResourceID] = [:]
        processIDs.reserveCapacity(processes.count)
        for process in processes {
            let pid = process.identity.pid
            if let existing = processIDs[pid], existing != process.resourceID {
                throw PortObserverError.conflictingResourceIDs(pid: pid)
            }
            processIDs[pid] = process.resourceID
        }

        let sortedPIDs = processIDs.keys.sorted()
        var accumulatedOutputBytes = 0
        var observedRows: [PortObservation] = []
        var observedKeys: Set<RowKey> = []

        for batchStart in stride(
            from: 0,
            to: sortedPIDs.count,
            by: Self.maximumProcessIDsPerRequest
        ) {
            let batchEnd = min(
                batchStart + Self.maximumProcessIDsPerRequest,
                sortedPIDs.count
            )
            let selectedPIDs = sortedPIDs[batchStart..<batchEnd]
                .map(String.init)
                .joined(separator: ",")
            let batchStartedAt = monotonicNow()
            guard batchStartedAt < deadline else {
                throw CommandRunnerError.timedOut
            }
            let result = try await runner.run(
                CommandRequest(
                    executable: "/usr/sbin/lsof",
                    arguments: [
                        "-nP", "-a", "-p", selectedPIDs, "-iTCP", "-sTCP:LISTEN", "-Fpcn",
                    ],
                    environment: [:],
                    timeout: batchStartedAt.duration(to: deadline),
                    maximumOutputBytes: Self.maximumAccumulatedOutputBytes,
                    acceptedExitCodes: [0, 1]
                ))
            guard monotonicNow() < deadline else {
                throw CommandRunnerError.timedOut
            }

            let (batchOutputBytes, overflowed) = result.stdout.count.addingReportingOverflow(
                result.stderr.count
            )
            guard !overflowed,
                batchOutputBytes <= Self.maximumAccumulatedOutputBytes,
                accumulatedOutputBytes
                    <= Self.maximumAccumulatedOutputBytes - batchOutputBytes
            else {
                throw CommandRunnerError.outputLimitExceeded
            }
            accumulatedOutputBytes += batchOutputBytes

            switch result.exitCode {
            case 0:
                let rows = try Self.parseLsof(
                    String(decoding: result.stdout, as: UTF8.self),
                    processIDs: processIDs
                )
                for row in rows {
                    let key = RowKey(
                        transport: row.transport,
                        localAddress: row.localAddress,
                        port: row.port,
                        ownerProcessID: row.ownerProcessID
                    )
                    if observedKeys.insert(key).inserted {
                        observedRows.append(row)
                    }
                }
            case 1:
                guard result.stdout.isEmpty, result.stderr.isEmpty else {
                    throw CommandRunnerError.nonZeroExit(1)
                }
            default:
                throw CommandRunnerError.nonZeroExit(result.exitCode)
            }
        }
        return observedRows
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
