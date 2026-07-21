import Foundation
import GroundControlModel
import SystemSupport

public struct WorktreeObserver: WorktreeObserving {
    private let runner: any CommandRunning

    public init(runner: any CommandRunning = CommandRunner()) {
        self.runner = runner
    }

    public func scan(processes: [ProcessObservation]) async throws -> [WorktreeObservation] {
        let candidates = Dictionary(
            grouping: processes.compactMap { process in
                process.workingDirectory.map { ($0, process.resourceID) }
            }, by: \.0)

        var sourceIDsByRoot: [String: Set<ResourceID>] = [:]
        for (workingDirectory, sources) in candidates {
            do {
                let rootResult = try await runner.run(
                    gitRequest([
                        "-C", workingDirectory, "rev-parse", "--show-toplevel",
                    ]))
                guard let root = firstLine(of: rootResult.stdout), !root.isEmpty else { continue }
                sourceIDsByRoot[root, default: []].formUnion(sources.map(\.1))
            } catch CommandRunnerError.nonZeroExit {
                continue
            }
        }

        var rows: [WorktreeObservation] = []
        for root in sourceIDsByRoot.keys.sorted() {
            do {
                let status = try await runner.run(
                    gitRequest([
                        "-C", root, "status", "--porcelain=v2", "-z", "--untracked-files=normal",
                    ]))
                rows.append(
                    WorktreeObservation(
                        rootPath: root,
                        isDirty: !status.stdout.isEmpty,
                        sourceProcessIDs: (sourceIDsByRoot[root] ?? []).sorted {
                            $0.rawValue < $1.rawValue
                        }
                    ))
            } catch CommandRunnerError.nonZeroExit {
                continue
            }
        }
        return rows
    }

    private func gitRequest(_ arguments: [String]) -> CommandRequest {
        CommandRequest(
            executable: "/usr/bin/git",
            arguments: arguments,
            environment: [:],
            timeout: .seconds(2),
            maximumOutputBytes: 2 * 1_024 * 1_024
        )
    }

    private func firstLine(of data: Data) -> String? {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)
    }
}
