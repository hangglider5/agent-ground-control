import ActionPlanner
import Darwin
import Foundation
import GroundControlModel
import SystemSupport

public struct LaunchctlExecutor: OperationExecuting, Sendable {
    private let allowedLabels: Set<String>
    private let runner: any CommandRunning
    private let uid: UInt32

    public init(
        allowedLabels: Set<String>,
        runner: any CommandRunning = CommandRunner()
    ) {
        self.allowedLabels = allowedLabels
        self.runner = runner
        uid = getuid()
    }

    init(
        allowedLabels: Set<String>,
        runner: any CommandRunning,
        uid: UInt32
    ) {
        self.allowedLabels = allowedLabels
        self.runner = runner
        self.uid = uid
    }

    public func execute(_ operation: PlannedOperation) async -> OperationResult {
        guard case .launchctl(let label, let actionValue) = operation,
            let action = LaunchctlAction(rawValue: actionValue),
            allowedLabels.contains(label),
            Self.validLabel(label)
        else {
            return failure(operation, .notAllowListed)
        }
        let target = "gui/\(uid)/\(label)"
        let arguments: [String]
        switch action {
        case .kickstart:
            arguments = ["kickstart", "-k", target]
        case .bootout:
            arguments = ["bootout", target]
        }

        do {
            let result = try await runner.run(
                CommandRequest(
                    executable: "/bin/launchctl",
                    arguments: arguments,
                    environment: [:],
                    timeout: .seconds(2),
                    maximumOutputBytes: 1_024 * 1_024
                ))
            guard result.exitCode == 0 else { return failure(operation, .commandFailed) }
            return OperationResult(operation: operation, succeeded: true, errorCode: nil)
        } catch {
            return failure(operation, .commandFailed)
        }
    }

    private static func validLabel(_ label: String) -> Bool {
        !label.isEmpty
            && label.count <= 255
            && label.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
    }

    private func failure(
        _ operation: PlannedOperation,
        _ code: NativeExecutionErrorCode
    ) -> OperationResult {
        OperationResult(operation: operation, succeeded: false, errorCode: code.rawValue)
    }
}
